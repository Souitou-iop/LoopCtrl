// Package gateway implements the unified desktop control plane: device pool,
// single-lease locking, safety policy enforcement, dual-mode approvals,
// single-stream video fan-out, and event delivery.
package gateway

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/approval"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver/loopctrl"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/history"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/policy"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/recording"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

// Options configure a Gateway.
type Options struct {
	Providers        []driver.Provider
	Policy           *policy.Engine
	ApprovalMode     approval.Mode
	ApprovalTTL      time.Duration
	ApprovalWait     time.Duration
	DiscoverInterval time.Duration
	LeaseIdleTimeout time.Duration
	Webhook          WebhookConfig
	History          *history.Store
	RecordingEnabled bool
	RecordingDir     string
}

type leaseState struct {
	sessionID     string
	agentName     string
	taskID        string
	taskName      string
	apps          []string
	readOnly      bool
	taskAllowed   map[string]bool
	unblockedApps map[string]bool
	steps         int
	startedAt     time.Time
	lastUsed      time.Time
}

type deviceRecord struct {
	info             driver.Info
	provider         driver.Provider
	dev              driver.Device
	refs             *screen.Refs
	lastScreen       screen.Screen
	lastShot         []byte
	hub              *streamHub
	recorder         *recording.Recorder
	recTaskID        string
	lease            *leaseState
	leaseGen         uint64
	leaseEnded       time.Time
	paused           bool
	tookOver         bool
	handBackWaiters  []chan struct{}
	takeOverReported map[string]bool
	stoppedFor       map[string]bool
}

// Gateway coordinates all phone connections, policies, approvals, and streams.
type Gateway struct {
	providers  []driver.Provider
	policy     *policy.Engine
	approvals  *approval.Center
	events     *eventBus
	history    *history.Store
	recEnabled bool
	recDir     string
	globalRO   bool
	idleTTL    time.Duration

	mu       sync.Mutex
	devices  map[string]*deviceRecord
	tasks    []TaskView
	sessions map[string]*Session
	closed   bool

	stopCh chan struct{}
	wg     sync.WaitGroup
}

// New creates and starts a Gateway.
func New(opts Options) *Gateway {
	pol := opts.Policy
	if pol == nil {
		pol = policy.DefaultEngine(policy.PresetPaymentsOnly)
	}
	discoverEvery := opts.DiscoverInterval
	if discoverEvery <= 0 {
		discoverEvery = 2 * time.Second
	}
	idleTTL := opts.LeaseIdleTimeout
	if idleTTL <= 0 {
		idleTTL = 10 * time.Minute
	}
	recDir := opts.RecordingDir
	if recDir == "" && opts.History != nil {
		recDir = opts.History.RecordingsDir()
	}
	if opts.History != nil {
		_ = opts.History.EndUnfinished("stopped")
	}

	bus := newEventBus(opts.Webhook)
	g := &Gateway{
		providers:  opts.Providers,
		policy:     pol,
		events:     bus,
		history:    opts.History,
		recEnabled: opts.RecordingEnabled,
		recDir:     recDir,
		idleTTL:    idleTTL,
		devices:    make(map[string]*deviceRecord),
		sessions:   make(map[string]*Session),
		stopCh:     make(chan struct{}),
	}

	g.approvals = approval.NewCenter(approval.Options{
		Mode:       opts.ApprovalMode,
		TTL:        opts.ApprovalTTL,
		WaitWindow: opts.ApprovalWait,
		OnExternalRequest: func(req approval.Request) {
			g.events.Emit(Event{
				Type:     "approval.requested",
				DeviceID: req.DeviceID,
				TaskID:   req.TaskID,
				Detail:   req.Summary,
				Data:     req,
			})
		},
		OnChanged: func() {
			g.events.Emit(Event{Type: "needs.changed"})
		},
	})

	// Perform initial discovery synchronously so callers see connected phones immediately.
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	g.refreshDevices(ctx)
	cancel()

	g.wg.Add(1)
	go g.loop(discoverEvery)
	return g
}

func (g *Gateway) loop(interval time.Duration) {
	defer g.wg.Done()
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		select {
		case <-g.stopCh:
			return
		case <-ticker.C:
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			g.refreshDevices(ctx)
			cancel()
			g.expireIdleLeases()
		}
	}
}

// Refresh triggers immediate discovery across all configured providers.
func (g *Gateway) Refresh(ctx context.Context) {
	g.refreshDevices(ctx)
}

func (g *Gateway) refreshDevices(ctx context.Context) {
	type candidate struct {
		info driver.Info
		prov driver.Provider
	}
	var all []candidate
	for _, p := range g.providers {
		infos, err := p.Discover(ctx)
		if err != nil {
			continue
		}
		for _, info := range infos {
			if info.PhysicalID == "" {
				info.PhysicalID = info.ID
			}
			all = append(all, candidate{info: info, prov: p})
		}
	}
	best := make(map[string]candidate, len(all))
	for _, c := range all {
		key := c.info.PhysicalID
		if prev, ok := best[key]; !ok || routeRank(c.info, c.prov) < routeRank(prev.info, prev.prov) {
			best[key] = c
		}
	}
	seen := make(map[string]bool, len(best))
	g.mu.Lock()
	for key, c := range best {
		info, p := c.info, c.prov
		seen[key] = true
		rec, ok := g.devices[key]
		if !ok {
			rec = &deviceRecord{
				info:             info,
				provider:         p,
				refs:             screen.NewRefs(),
				takeOverReported: make(map[string]bool),
				stoppedFor:       make(map[string]bool),
			}
			rec.hub = newStreamHub(
				key,
				func(sctx context.Context, opt driver.StreamOptions) (driver.Stream, error) {
					dev, err := g.ensureOpen(sctx, key)
					if err != nil {
						return nil, err
					}
					return dev.OpenStream(sctx, opt)
				},
				func(devID string) {
					_ = g.TakeOver(devID)
				},
				func(devID string, addrs []string) {
					g.forwardLANHints(devID, addrs)
				},
			)
			g.devices[key] = rec
			g.events.Emit(Event{Type: "device.online", DeviceID: key, Detail: info.Name})
			continue
		}

		prevState := rec.info.State
		if rec.info.Endpoint != info.Endpoint || rec.info.Route != info.Route || rec.info.State == driver.StateOffline {
			// Route changed or the preferred route returned. Re-open through the
			// selected provider on the next operation.
			rec.dev = nil
		}
		rec.info = info
		rec.provider = p
		if prevState != info.State {
			g.events.Emit(Event{Type: "device.state_changed", DeviceID: key, Detail: string(info.State)})
		}
	}
	for key, rec := range g.devices {
		if !seen[key] && rec.info.State != driver.StateOffline {
			rec.info.State = driver.StateOffline
			rec.info.Detail = "Route unavailable"
			g.events.Emit(Event{Type: "device.state_changed", DeviceID: key, Detail: string(driver.StateOffline)})
		}
	}
	g.mu.Unlock()
	if g.history != nil {
		for _, c := range best {
			_ = g.history.UpsertDevice(c.info)
		}
	}
}

func routeRank(info driver.Info, p driver.Provider) int {
	route := strings.ToLower(info.Route)
	if route == "" {
		route = strings.ToLower(p.Name()) + "-" + string(info.Transport)
	}
	switch route {
	case "pinky-usb":
		return 10
	case "pinky-wifi":
		return 20
	case "loopctrl-usb":
		return 30
	case "loopctrl-lan", "loopctrl-wifi":
		return 40
	case "loopctrl-tailnet":
		return 50
	case "loopctrl-relay":
		return 60
	}
	return info.Transport.Priority() * 10
}

func (g *Gateway) forwardLANHints(deviceID string, addrs []string) {
	for _, p := range g.providers {
		if lp, ok := p.(*loopctrl.Provider); ok {
			lp.UpdateLANHints(deviceID, addrs)
		}
	}
}

// OpenSession creates an agent Session.
func (g *Gateway) OpenSession(agentName string, remote bool) *Session {
	if agentName == "" {
		agentName = "Agent"
	}
	s := &Session{
		id:        newID("sess"),
		agentName: agentName,
		remote:    remote,
		g:         g,
	}
	g.mu.Lock()
	g.sessions[s.id] = s
	g.mu.Unlock()
	return s
}

func (g *Gateway) Devices() []DeviceView {
	g.mu.Lock()
	defer g.mu.Unlock()

	openNeeds := map[string]bool{}
	for _, req := range g.approvals.OpenRequests() {
		openNeeds[req.DeviceID] = true
	}

	out := make([]DeviceView, 0, len(g.devices))
	for _, rec := range g.devices {
		v := DeviceView{
			Info:       rec.info,
			LeaseGen:   rec.leaseGen,
			LeaseEnded: rec.leaseEnded,
			Streaming:  rec.hub != nil && rec.hub.Streaming(),
			Paused:     rec.paused,
		}
		switch {
		case rec.info.State == driver.StateOffline || rec.paused:
			v.Status = DeviceOffline
			v.StatusLine = "Offline"
			if rec.paused {
				v.StatusLine = "Paused"
			}
		case rec.tookOver:
			v.Status = DeviceInControl
			v.StatusLine = "You're in control"
		case openNeeds[rec.info.ID]:
			v.Status = DeviceNeedsYou
			v.StatusLine = "Needs approval"
		case rec.info.State == driver.StateUnauthorized || rec.info.State == driver.StateNeedsSetup:
			v.Status = DeviceNeedsSetup
			v.StatusLine = "Needs setup"
		case rec.lastScreen.Locked:
			v.Status = DeviceLocked
			v.StatusLine = "Locked"
		case rec.lease != nil:
			v.Status = DeviceWorking
			v.TaskID = rec.lease.taskID
			v.AgentName = rec.lease.agentName
			v.StatusLine = rec.lease.agentName + " · " + rec.lease.taskName
		default:
			v.Status = DeviceIdle
			v.StatusLine = "Idle"
		}
		out = append(out, v)
	}
	slices.SortFunc(out, func(a, b DeviceView) int {
		return strings.Compare(a.Info.ID, b.Info.ID)
	})
	return out
}

func (g *Gateway) Tasks() []TaskView {
	g.mu.Lock()
	defer g.mu.Unlock()
	out := make([]TaskView, 0, len(g.tasks)+len(g.devices))
	out = append(out, g.tasks...)
	for _, rec := range g.devices {
		if rec.lease != nil {
			st := "running"
			if rec.tookOver {
				st = "paused"
			}
			out = append(out, TaskView{
				ID:        rec.lease.taskID,
				DeviceID:  rec.info.ID,
				AgentName: rec.lease.agentName,
				Name:      rec.lease.taskName,
				Status:    st,
				Steps:     rec.lease.steps,
				StartedAt: rec.lease.startedAt,
			})
		}
	}
	return out
}

func (g *Gateway) Needs() []NeedView {
	reqs := g.approvals.OpenRequests()
	out := make([]NeedView, 0, len(reqs))
	for i := range reqs {
		r := reqs[i]
		out = append(out, NeedView{
			ID:          r.ID,
			Kind:        NeedApproval,
			DeviceID:    r.DeviceID,
			DeviceName:  r.DeviceName,
			AgentName:   r.TaskName,
			TaskName:    r.TaskName,
			Rule:        r.Rule,
			Summary:     r.Summary,
			TargetLabel: r.TargetLabel,
			Screenshot:  r.ScreenshotJPEG,
			Approval:    &r,
			CreatedAt:   r.CreatedAt,
			ExpiresAt:   r.ExpiresAt,
		})
	}
	return out
}

func (g *Gateway) Subscribe(ctx context.Context) <-chan Event {
	return g.events.Subscribe(ctx)
}

func (g *Gateway) Decide(needID string, d approval.Decision, note string) error {
	req, err := g.approvals.Decide(needID, d, note)
	if err != nil {
		return err
	}
	if g.history != nil {
		_ = g.history.UpdateApprovalDecision(req.ID, string(d), note, time.Now())
	}
	g.events.Emit(Event{
		Type:     "approval.decided",
		DeviceID: req.DeviceID,
		TaskID:   req.TaskID,
		Detail:   string(d),
	})
	return nil
}

// History returns the persistent SQLite history store, or nil when disabled.
func (g *Gateway) History() *history.Store {
	return g.history
}

// PolicyPreset returns the active safety policy preset.
func (g *Gateway) PolicyPreset() policy.Preset {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.policy == nil {
		return policy.PresetPaymentsOnly
	}
	return g.policy.Preset
}

// SetPolicyPreset hot-swaps the active safety policy preset.
func (g *Gateway) SetPolicyPreset(p policy.Preset) {
	if p == "" {
		p = policy.PresetPaymentsOnly
	}
	g.mu.Lock()
	g.policy = policy.DefaultEngine(p)
	g.mu.Unlock()
	g.events.Emit(Event{Type: "settings.changed", Detail: string(p)})
}

// GlobalReadOnly reports whether global read-only mode is enabled.
func (g *Gateway) GlobalReadOnly() bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.globalRO
}

// SetGlobalReadOnly toggles global read-only mode across sessions.
func (g *Gateway) SetGlobalReadOnly(on bool) {
	g.mu.Lock()
	g.globalRO = on
	g.mu.Unlock()
	g.events.Emit(Event{Type: "settings.changed", Detail: "read_only"})
}

// RecordingEnabled reports whether new tasks record fMP4 video.
func (g *Gateway) RecordingEnabled() bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.recEnabled
}

// SetRecordingEnabled toggles fMP4 task recording for subsequent tasks.
func (g *Gateway) SetRecordingEnabled(on bool) {
	g.mu.Lock()
	g.recEnabled = on
	g.mu.Unlock()
	g.events.Emit(Event{Type: "settings.changed", Detail: "recording"})
}

// Screenshot captures an instantaneous screenshot image from deviceID.
func (g *Gateway) Screenshot(ctx context.Context, deviceID string) ([]byte, string, error) {
	dev, err := g.ensureOpen(ctx, deviceID)
	if err != nil {
		return nil, "", err
	}
	return dev.Screenshot(ctx, driver.ScreenshotOptions{Format: "jpeg"})
}

// TakeOver pauses any running agent task on deviceID so the person is in control.
func (g *Gateway) TakeOver(deviceID string) error {
	g.mu.Lock()
	_, rec, ok := g.findRecordLocked(deviceID)
	if !ok {
		g.mu.Unlock()
		return fmt.Errorf("device %q not found", deviceID)
	}
	changed := !rec.tookOver
	rec.tookOver = true
	if changed {
		rec.takeOverReported = make(map[string]bool)
	}
	taskID := ""
	if rec.lease != nil {
		taskID = rec.lease.taskID
	}
	g.mu.Unlock()

	if changed {
		g.events.Emit(Event{
			Type:     "device.takeover",
			DeviceID: deviceID,
			TaskID:   taskID,
			Detail:   "person took over control",
		})
	}
	return nil
}

// HandBack returns control from the person to the waiting agent task.
func (g *Gateway) HandBack(deviceID, _ string) error {
	g.mu.Lock()
	_, rec, ok := g.findRecordLocked(deviceID)
	if !ok {
		g.mu.Unlock()
		return fmt.Errorf("device %q not found", deviceID)
	}
	rec.tookOver = false
	rec.takeOverReported = make(map[string]bool)
	waiters := rec.handBackWaiters
	rec.handBackWaiters = nil
	g.mu.Unlock()

	for _, ch := range waiters {
		close(ch)
	}
	g.events.Emit(Event{Type: "device.handback", DeviceID: deviceID})
	return nil
}

// Stop immediately terminates the running task lease on deviceID.
func (g *Gateway) Stop(deviceID string) error {
	g.mu.Lock()
	_, rec, ok := g.findRecordLocked(deviceID)
	if !ok {
		g.mu.Unlock()
		return fmt.Errorf("device %q not found", deviceID)
	}
	var ended []endedLease
	if rec.lease != nil {
		rec.stoppedFor[rec.lease.sessionID] = true
		if tv, r, ok := g.archiveLeaseLocked(rec, "stopped"); ok {
			ended = append(ended, endedLease{tv: tv, rec: r, status: "stopped"})
		}
	}
	rec.tookOver = false
	waiters := rec.handBackWaiters
	rec.handBackWaiters = nil
	g.mu.Unlock()

	g.finishLeases(ended)
	for _, ch := range waiters {
		close(ch)
	}
	g.events.Emit(Event{Type: "device.stopped", DeviceID: deviceID})
	return nil
}

// StopAll terminates every active task lease across all devices.
func (g *Gateway) StopAll() error {
	g.mu.Lock()
	ids := make([]string, 0, len(g.devices))
	for id := range g.devices {
		ids = append(ids, id)
	}
	g.mu.Unlock()
	for _, id := range ids {
		_ = g.Stop(id)
	}
	return nil
}

func (g *Gateway) Stream(ctx context.Context, deviceID string, opt driver.StreamOptions) (driver.Stream, error) {
	g.mu.Lock()
	_, rec, ok := g.findRecordLocked(deviceID)
	g.mu.Unlock()
	if !ok {
		return nil, fmt.Errorf("device %q not found", deviceID)
	}
	return rec.hub.Subscribe(ctx, opt)
}

func (g *Gateway) Audio(ctx context.Context, deviceID string) (AudioInfo, error) {
	dev, err := g.ensureOpen(ctx, deviceID)
	if err != nil {
		return AudioInfo{}, err
	}
	info := dev.Info()
	out := AudioInfo{Mode: driver.AudioOff, Platform: info.Platform, SampleRate: 48000, Channels: 2, Bits: 16, Status: "unsupported", Backend: "none"}
	if c, ok := dev.(driver.AudioController); ok {
		out.Mode = c.AudioMode()
		out.CanBoth, out.CanComputer = true, true
		out.Status = "ready"
		out.Backend = "driver"
		if info.Platform == driver.PlatformAndroid {
			out.Backend = "scrcpy"
		}
		if info.Platform == driver.PlatformIOS {
			out.Backend = "aac-eld"
		}
		return out, nil
	}
	out.Reason = "device driver does not expose audio control"
	return out, nil
}

func (g *Gateway) SetAudioMode(ctx context.Context, deviceID string, mode driver.AudioMode) (AudioInfo, error) {
	dev, err := g.ensureOpen(ctx, deviceID)
	if err != nil {
		return AudioInfo{}, err
	}
	c, ok := dev.(driver.AudioController)
	if !ok {
		info, _ := g.Audio(ctx, deviceID)
		return info, driver.ErrUnsupported
	}
	if err := c.SetAudioMode(ctx, mode); err != nil {
		return AudioInfo{}, err
	}
	return g.Audio(ctx, deviceID)
}

func (g *Gateway) OpenAudio(ctx context.Context, deviceID string) (driver.AudioStream, error) {
	dev, err := g.ensureOpen(ctx, deviceID)
	if err != nil {
		return nil, err
	}
	c, ok := dev.(driver.AudioController)
	if !ok {
		return nil, driver.ErrUnsupported
	}
	return c.AudioStream(ctx)
}

func (g *Gateway) SetWiFi(on bool) error {
	for _, p := range g.providers {
		if x, ok := p.(interface{ SetWiFi(bool) }); ok {
			x.SetWiFi(on)
			return nil
		}
	}
	return driver.ErrUnsupported
}

func (g *Gateway) UseOverWiFi(deviceID string) error {
	for _, p := range g.providers {
		if x, ok := p.(interface{ UseOverWiFi(string) }); ok {
			x.UseOverWiFi(deviceID)
			return nil
		}
	}
	return driver.ErrUnsupported
}

func (g *Gateway) Touch(deviceID string, a driver.TouchAction, p screen.Point) error {
	_ = g.TakeOver(deviceID)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	dev, err := g.ensureOpen(ctx, deviceID)
	if err != nil {
		return err
	}
	return dev.Touch(ctx, a, p)
}

func (g *Gateway) Key(deviceID string, k driver.Key) error {
	_ = g.TakeOver(deviceID)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	dev, err := g.ensureOpen(ctx, deviceID)
	if err != nil {
		return err
	}
	return dev.Key(ctx, k)
}

func (g *Gateway) Text(deviceID string, text string) error {
	_ = g.TakeOver(deviceID)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	dev, err := g.ensureOpen(ctx, deviceID)
	if err != nil {
		return err
	}
	return dev.Type(ctx, text, driver.TypeOptions{})
}

// AddEndpoint registers an explicit LoopCtrl phone endpoint and runs discovery.
func (g *Gateway) AddEndpoint(endpoint string) error {
	added := false
	for _, p := range g.providers {
		if lp, ok := p.(*loopctrl.Provider); ok {
			lp.AddEndpoint(endpoint)
			added = true
		}
	}
	if !added {
		return errors.New("no loopctrl provider configured")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	g.refreshDevices(ctx)
	return nil
}

// Close shuts down the gateway, active streams, recorders, and event dispatcher.
func (g *Gateway) Close() {
	g.mu.Lock()
	if g.closed {
		g.mu.Unlock()
		return
	}
	g.closed = true
	hubs := make([]*streamHub, 0, len(g.devices))
	devs := make([]driver.Device, 0, len(g.devices))
	var ended []endedLease
	for _, rec := range g.devices {
		if rec.lease != nil {
			if tv, r, ok := g.archiveLeaseLocked(rec, "stopped"); ok {
				ended = append(ended, endedLease{tv: tv, rec: r, status: "stopped"})
			}
		} else if rec.recorder != nil {
			ended = append(ended, endedLease{tv: TaskView{ID: rec.recTaskID}, rec: rec.recorder, status: "stopped"})
			rec.recorder = nil
		}
		if rec.hub != nil {
			hubs = append(hubs, rec.hub)
		}
		if rec.dev != nil {
			devs = append(devs, rec.dev)
		}
	}
	g.mu.Unlock()

	close(g.stopCh)
	g.wg.Wait()
	g.finishLeases(ended)
	for _, h := range hubs {
		h.Close()
	}
	for _, d := range devs {
		_ = d.Close()
	}
	g.events.Close()
}

func (g *Gateway) ensureOpen(ctx context.Context, deviceID string) (driver.Device, error) {
	g.mu.Lock()
	key, rec, ok := g.findRecordLocked(deviceID)
	if !ok {
		g.mu.Unlock()
		return nil, fmt.Errorf("%w: %s", driver.ErrOffline, deviceID)
	}
	if rec.dev != nil {
		dev := rec.dev
		g.mu.Unlock()
		return dev, nil
	}
	prov := rec.provider
	g.mu.Unlock()

	dev, err := prov.Open(ctx, rec.info.ID)
	if err != nil {
		return nil, err
	}
	g.mu.Lock()
	if cur, ok := g.devices[key]; ok {
		if cur.dev == nil {
			cur.dev = dev
			cur.info = dev.Info()
		} else {
			_ = dev.Close()
			dev = cur.dev
		}
	}
	g.mu.Unlock()
	return dev, nil
}

func (g *Gateway) findRecordLocked(deviceID string) (string, *deviceRecord, bool) {
	if rec, ok := g.devices[deviceID]; ok {
		return deviceID, rec, true
	}
	for key, rec := range g.devices {
		if rec.info.ID == deviceID || rec.info.PhysicalID == deviceID {
			return key, rec, true
		}
	}
	return "", nil, false
}

func (g *Gateway) acquireLease(s *Session, req ConnectRequest) (*deviceRecord, *ActionResult) {
	g.mu.Lock()

	target, errOut := g.pickDeviceLocked(s.id, req.Device, req.Task)
	if errOut != nil {
		g.mu.Unlock()
		return nil, errOut
	}
	if target.stoppedFor[s.id] {
		g.mu.Unlock()
		r := ActionResult{Status: StatusStopped, DeviceID: target.info.ID, DeviceName: target.info.Name, Message: "Task stopped by user"}
		return nil, &r
	}
	if target.lease != nil {
		if target.lease.sessionID == s.id && target.lease.taskName == req.Task {
			target.lease.lastUsed = time.Now()
			cp := g.cloneRecordLocked(target)
			g.mu.Unlock()
			return cp, nil
		}
		holder := fmt.Sprintf("%s (%s)", target.lease.agentName, target.lease.taskName)
		devID := target.info.ID
		devName := target.info.Name
		g.mu.Unlock()
		r := ActionResult{
			Status:     StatusError,
			ErrorCode:  "lease_held",
			DeviceID:   devID,
			DeviceName: devName,
			Holder:     holder,
			Message:    fmt.Sprintf("Device is held by %s", holder),
		}
		return nil, &r
	}

	target.leaseGen++
	taskID := newID("task")
	startedAt := time.Now()
	target.lease = &leaseState{
		sessionID:     s.id,
		agentName:     s.agentName,
		taskID:        taskID,
		taskName:      req.Task,
		apps:          slices.Clone(req.Apps),
		readOnly:      req.ReadOnly,
		taskAllowed:   make(map[string]bool),
		unblockedApps: make(map[string]bool),
		startedAt:     startedAt,
		lastUsed:      startedAt,
	}
	devID := target.info.ID
	devName := target.info.Name
	recEnabled := g.recEnabled && g.recDir != ""
	recDir := g.recDir
	cp := g.cloneRecordLocked(target)
	g.mu.Unlock()

	if g.history != nil {
		_ = g.history.StartSession(s.id, s.agentName)
		_ = g.history.StartTask(history.TaskRecord{
			ID:         taskID,
			SessionID:  s.id,
			DeviceID:   devID,
			DeviceName: devName,
			Agent:      s.agentName,
			Title:      req.Task,
			Status:     "running",
			StartedAt:  startedAt,
		})
	}
	if recEnabled {
		go g.startTaskRecorder(devID, taskID, filepath.Join(recDir, taskID+".mp4"))
	}
	g.events.Emit(Event{Type: "task.started", DeviceID: devID, TaskID: taskID, Detail: req.Task})
	return cp, nil
}

func (g *Gateway) pickDeviceLocked(sessionID, query, task string) (*deviceRecord, *ActionResult) {
	if query != "" {
		q := strings.ToLower(strings.TrimSpace(query))
		var matches []*deviceRecord
		for _, rec := range g.devices {
			idLow := strings.ToLower(rec.info.ID)
			nameLow := strings.ToLower(rec.info.Name)
			if idLow == q || nameLow == q || (len(q) >= 4 && strings.HasPrefix(idLow, q)) {
				matches = append(matches, rec)
			}
		}
		if len(matches) == 0 {
			r := errRes("device_offline", fmt.Sprintf("device %q not found", query))
			return nil, &r
		}
		if len(matches) > 1 {
			r := errRes("invalid_argument", fmt.Sprintf("device %q matches multiple phones", query))
			return nil, &r
		}
		return matches[0], nil
	}

	// If session already runs this task on a device, return it.
	for _, rec := range g.devices {
		if rec.lease != nil && rec.lease.sessionID == sessionID && rec.lease.taskName == task {
			return rec, nil
		}
	}

	var online []*deviceRecord
	for _, rec := range g.devices {
		if rec.info.State != driver.StateOffline && !rec.paused {
			online = append(online, rec)
		}
	}
	if len(online) == 1 {
		return online[0], nil
	}
	if len(online) == 0 {
		r := errRes("device_offline", "no online device available")
		return nil, &r
	}
	r := errRes("invalid_argument", "multiple devices online; pass device id or name")
	return nil, &r
}

func (g *Gateway) resolveHeld(sessionID, query string) (*deviceRecord, *ActionResult) {
	g.mu.Lock()
	defer g.mu.Unlock()

	if query != "" {
		rec, errOut := g.pickDeviceLocked(sessionID, query, "")
		if errOut != nil {
			return nil, errOut
		}
		if rec.stoppedFor[sessionID] {
			r := ActionResult{Status: StatusStopped, DeviceID: rec.info.ID, DeviceName: rec.info.Name, Message: "Task stopped by user"}
			return nil, &r
		}
		if rec.lease == nil || rec.lease.sessionID != sessionID {
			if rec.lease != nil {
				r := ActionResult{
					Status:    StatusError,
					ErrorCode: "lease_held",
					Holder:    fmt.Sprintf("%s (%s)", rec.lease.agentName, rec.lease.taskName),
					Message:   "Device is held by another session",
				}
				return nil, &r
			}
			r := errRes("invalid_argument", "device is not connected to this session; call phone_connect first")
			return nil, &r
		}
		rec.lease.lastUsed = time.Now()
		return g.cloneRecordLocked(rec), nil
	}

	var held []*deviceRecord
	for _, rec := range g.devices {
		if rec.lease != nil && rec.lease.sessionID == sessionID {
			held = append(held, rec)
		}
	}
	if len(held) == 1 {
		held[0].lease.lastUsed = time.Now()
		return g.cloneRecordLocked(held[0]), nil
	}
	if len(held) == 0 {
		r := errRes("invalid_argument", "no device held by this session; call phone_connect first")
		return nil, &r
	}
	r := errRes("invalid_argument", "session holds multiple devices; specify device")
	return nil, &r
}

func (g *Gateway) cloneRecordLocked(rec *deviceRecord) *deviceRecord {
	cp := *rec
	if rec.lease != nil {
		lcp := *rec.lease
		cp.lease = &lcp
	}
	return &cp
}

type endedLease struct {
	tv     TaskView
	rec    *recording.Recorder
	status string
}

func (g *Gateway) releaseSessionLeases(sessionID string) int {
	g.mu.Lock()
	var ended []endedLease
	count := 0
	for _, rec := range g.devices {
		if rec.lease != nil && rec.lease.sessionID == sessionID {
			if tv, r, ok := g.archiveLeaseLocked(rec, "released"); ok {
				ended = append(ended, endedLease{tv: tv, rec: r, status: "released"})
			}
			count++
		}
	}
	g.mu.Unlock()
	g.finishLeases(ended)
	if g.history != nil && count > 0 {
		_ = g.history.EndSession(sessionID, "released")
	}
	return count
}

func (g *Gateway) endLease(deviceID, outcome string) {
	g.mu.Lock()
	var ended []endedLease
	_, rec, ok := g.findRecordLocked(deviceID)
	if ok && rec.lease != nil {
		if tv, r, ok := g.archiveLeaseLocked(rec, outcome); ok {
			ended = append(ended, endedLease{tv: tv, rec: r, status: outcome})
		}
	}
	g.mu.Unlock()
	g.finishLeases(ended)
}

func (g *Gateway) archiveLeaseLocked(rec *deviceRecord, status string) (TaskView, *recording.Recorder, bool) {
	if rec.lease == nil {
		return TaskView{}, nil, false
	}
	if status == "" {
		status = "done"
	}
	tv := TaskView{
		ID:        rec.lease.taskID,
		DeviceID:  rec.info.ID,
		AgentName: rec.lease.agentName,
		Name:      rec.lease.taskName,
		Status:    status,
		Steps:     rec.lease.steps,
		StartedAt: rec.lease.startedAt,
		EndedAt:   time.Now(),
	}
	g.tasks = append(g.tasks, tv)
	if len(g.tasks) > 200 {
		g.tasks = g.tasks[len(g.tasks)-200:]
	}
	r := rec.recorder
	rec.recorder = nil
	rec.recTaskID = ""
	rec.lease = nil
	rec.leaseEnded = time.Now()
	g.events.Emit(Event{Type: "task.ended", DeviceID: rec.info.ID, TaskID: tv.ID, Detail: status})
	return tv, r, true
}

func (g *Gateway) finishLeases(ended []endedLease) {
	for _, item := range ended {
		if item.rec != nil {
			sum, _ := item.rec.Stop()
			if g.history != nil && sum.FramesWritten > 0 {
				_ = g.history.RecordVideo(history.RecordingRecord{
					TaskID:     item.tv.ID,
					Path:       sum.Path,
					Codec:      sum.Codec,
					Width:      sum.Width,
					Height:     sum.Height,
					DurationMS: sum.DurationMS,
					Size:       sum.Size,
					StartedAt:  item.tv.StartedAt,
				})
			}
		}
		if g.history != nil && item.tv.ID != "" {
			_ = g.history.FinishTask(item.tv.ID, item.status, "")
		}
	}
}

func (g *Gateway) startTaskRecorder(deviceID, taskID, outPath string) {
	st, err := g.Stream(context.Background(), deviceID, driver.StreamOptions{Quality: "medium", Codec: "h264"})
	if err != nil {
		return
	}
	rec, err := recording.Start(context.Background(), recording.Options{
		Path:   outPath,
		Stream: st,
		PrivacyPause: func() bool {
			return g.shouldPauseRecording(deviceID)
		},
	})
	if err != nil {
		_ = st.Close()
		return
	}

	g.mu.Lock()
	_, dr, ok := g.findRecordLocked(deviceID)
	keep := ok && !g.closed && dr.lease != nil && dr.lease.taskID == taskID
	if keep {
		dr.recorder = rec
		dr.recTaskID = taskID
	}
	g.mu.Unlock()
	if !keep {
		_, _ = rec.Stop()
	}
}

func (g *Gateway) shouldPauseRecording(deviceID string) bool {
	g.mu.Lock()
	_, rec, ok := g.findRecordLocked(deviceID)
	if !ok {
		g.mu.Unlock()
		return true
	}
	if rec.tookOver || rec.lastScreen.Locked {
		g.mu.Unlock()
		return true
	}
	scr := rec.lastScreen
	pol := g.policy
	var unblocked map[string]bool
	if rec.lease != nil {
		unblocked = rec.lease.unblockedApps
	}
	g.mu.Unlock()

	if pol == nil {
		return false
	}
	v := pol.Evaluate(policy.ActionContext{
		Tool:          "phone_observe",
		Screen:        scr,
		UnblockedApps: unblocked,
	})
	return v.Decision == policy.Deny && v.Rule == "blocked_app"
}

func (g *Gateway) evaluatePolicy(actCtx policy.ActionContext) policy.Verdict {
	g.mu.Lock()
	pol := g.policy
	if g.globalRO {
		actCtx.ReadOnly = true
	}
	g.mu.Unlock()
	if pol == nil {
		pol = policy.DefaultEngine(policy.PresetPaymentsOnly)
	}
	return pol.Evaluate(actCtx)
}

func (g *Gateway) expireIdleLeases() {
	now := time.Now()
	g.mu.Lock()
	var ended []endedLease
	for _, rec := range g.devices {
		if rec.lease != nil && now.Sub(rec.lease.lastUsed) > g.idleTTL {
			if tv, r, ok := g.archiveLeaseLocked(rec, "idle_expired"); ok {
				ended = append(ended, endedLease{tv: tv, rec: r, status: "idle_expired"})
			}
		}
	}
	g.mu.Unlock()
	g.finishLeases(ended)
}

func (g *Gateway) assignRefs(deviceID string, scr *screen.Screen) {
	g.mu.Lock()
	_, rec, ok := g.findRecordLocked(deviceID)
	g.mu.Unlock()
	if !ok || rec.refs == nil {
		return
	}
	scr.Elements = rec.refs.Assign(scr.Elements)
}

func (g *Gateway) resolveRef(deviceID string, ref int) (screen.Element, bool) {
	g.mu.Lock()
	_, rec, ok := g.findRecordLocked(deviceID)
	g.mu.Unlock()
	if !ok || rec.refs == nil {
		return screen.Element{}, false
	}
	return rec.refs.Resolve(ref)
}

func (g *Gateway) storeLastScreen(deviceID string, scr screen.Screen) {
	g.mu.Lock()
	_, rec, ok := g.findRecordLocked(deviceID)
	if ok {
		rec.lastScreen = scr
	}
	g.mu.Unlock()
}

func (g *Gateway) lastScreen(deviceID string) screen.Screen {
	g.mu.Lock()
	defer g.mu.Unlock()
	_, rec, ok := g.findRecordLocked(deviceID)
	if ok {
		return rec.lastScreen
	}
	return screen.Screen{}
}

func (g *Gateway) grantTaskKind(deviceID, kind string) {
	g.mu.Lock()
	_, rec, ok := g.findRecordLocked(deviceID)
	if ok && rec.lease != nil {
		rec.lease.taskAllowed[kind] = true
	}
	g.mu.Unlock()
}

func (g *Gateway) bumpTaskStep(deviceID string) int {
	g.mu.Lock()
	defer g.mu.Unlock()
	_, rec, ok := g.findRecordLocked(deviceID)
	if ok && rec.lease != nil {
		rec.lease.steps++
		return rec.lease.steps
	}
	return 0
}

func (g *Gateway) storeLastShot(deviceID string, shot []byte) {
	g.mu.Lock()
	_, rec, ok := g.findRecordLocked(deviceID)
	if ok {
		if shot == nil {
			rec.lastShot = nil
		} else {
			rec.lastShot = slices.Clone(shot)
		}
	}
	g.mu.Unlock()
}

func (g *Gateway) lastShot(deviceID string) []byte {
	g.mu.Lock()
	defer g.mu.Unlock()
	_, rec, ok := g.findRecordLocked(deviceID)
	if ok {
		return slices.Clone(rec.lastShot)
	}
	return nil
}

func (g *Gateway) recordHistoryStep(taskID string, idx int, tool, args, status, note, screenText string, beforeShot, afterShot []byte, sensitive bool, startedAt time.Time) {
	if g.history == nil || taskID == "" {
		return
	}
	_ = g.history.RecordStep(history.StepRecord{
		TaskID:     taskID,
		Idx:        idx,
		Tool:       tool,
		Args:       args,
		Status:     status,
		Note:       note,
		ScreenText: screenText,
		StartedAt:  startedAt,
		ElapsedMS:  max(0, time.Since(startedAt).Milliseconds()),
	}, beforeShot, afterShot, sensitive)
}

func (g *Gateway) waitHandBack(deviceID string) chan struct{} {
	g.mu.Lock()
	defer g.mu.Unlock()
	_, rec, ok := g.findRecordLocked(deviceID)
	if !ok || !rec.tookOver {
		return nil
	}
	ch := make(chan struct{})
	rec.handBackWaiters = append(rec.handBackWaiters, ch)
	return ch
}
