package gateway

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/approval"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/history"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/policy"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

// ActionStatus mirrors Pinky's structured tool status vocabulary.
type ActionStatus string

const (
	StatusSettled         ActionStatus = "settled"
	StatusUncertain       ActionStatus = "uncertain"
	StatusBlockedByPolicy ActionStatus = "blocked_by_policy"
	StatusApprovalDenied  ActionStatus = "approval_denied"
	StatusApprovalPending ActionStatus = "approval_pending"
	StatusStale           ActionStatus = "stale"
	StatusUserTookOver    ActionStatus = "user_took_over"
	StatusPaused          ActionStatus = "paused"
	StatusStopped         ActionStatus = "stopped"
	StatusDeviceLocked    ActionStatus = "device_locked"
	StatusDeviceNeedsSet  ActionStatus = "device_needs_setup"
	StatusError           ActionStatus = "error"
)

// ActionResult is the normalized response returned by Session tool calls.
type ActionResult struct {
	Status     ActionStatus `json:"status"`
	ErrorCode  string       `json:"error_code,omitempty"`
	DeviceID   string       `json:"device_id,omitempty"`
	DeviceName string       `json:"device_name,omitempty"`
	Rule       string       `json:"rule,omitempty"`
	ApprovalID string       `json:"approval_id,omitempty"`
	Holder     string       `json:"holder,omitempty"`
	Setup      string       `json:"setup,omitempty"`
	Note       string       `json:"note,omitempty"`
	Message    string       `json:"message,omitempty"`
	ScreenText string       `json:"screen_text,omitempty"`
	Screenshot []byte       `json:"screenshot,omitempty"`
	MimeType   string       `json:"mime_type,omitempty"`
}

// FormatText renders ActionResult into Pinky-style compact agent text.
func (r ActionResult) FormatText() string {
	var head []string
	if r.Status == StatusError && r.ErrorCode != "" {
		head = append(head, "error: "+r.ErrorCode)
	} else {
		head = append(head, string(r.Status))
	}
	if r.DeviceName != "" {
		head = append(head, r.DeviceName)
	}
	if r.ApprovalID != "" {
		head = append(head, "approval_id: "+r.ApprovalID)
	}
	if r.Rule != "" {
		head = append(head, "rule: "+r.Rule)
	}
	if r.Holder != "" {
		head = append(head, "holder: "+r.Holder)
	}
	if r.Setup != "" {
		head = append(head, "setup: "+r.Setup)
	}

	lines := []string{strings.Join(head, " · ")}
	if r.Note != "" {
		lines = append(lines, fmt.Sprintf("note: %q", r.Note))
	}
	if r.Message != "" {
		lines = append(lines, r.Message)
	}
	if r.ScreenText != "" {
		lines = append(lines, r.ScreenText)
	}
	return strings.Join(lines, "\n")
}

// Session represents one connected agent's handle to the Gateway.
type Session struct {
	id        string
	agentName string
	remote    bool
	g         *Gateway

	mu     sync.Mutex
	closed bool
}

// ID returns the unique session ID.
func (s *Session) ID() string { return s.id }

// AgentName returns the agent display name.
func (s *Session) AgentName() string { return s.agentName }

// Close releases all leases held by this session and withdraws open approvals.
func (s *Session) Close() {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	s.mu.Unlock()

	s.g.approvals.WithdrawSession(s.id)
	s.g.releaseSessionLeases(s.id)
}

// ConnectRequest configures phone_connect.
type ConnectRequest struct {
	Device   string   `json:"device"`
	Task     string   `json:"task"`
	Apps     []string `json:"apps,omitempty"`
	ReadOnly bool     `json:"read_only,omitempty"`
}

// Connect leases a phone for a task and returns its initial screen.
func (s *Session) Connect(ctx context.Context, req ConnectRequest) ActionResult {
	if strings.TrimSpace(req.Task) == "" {
		return errRes("invalid_argument", "task is required")
	}
	rec, errResOut := s.g.acquireLease(s, req)
	if errResOut != nil {
		return *errResOut
	}
	if rec.info.State == driver.StateUnauthorized || rec.info.State == driver.StateNeedsSetup {
		setup := "pair"
		if rec.info.State == driver.StateNeedsSetup {
			setup = "setup"
		}
		return ActionResult{
			Status:     StatusDeviceNeedsSet,
			DeviceID:   rec.info.ID,
			DeviceName: rec.info.Name,
			Setup:      setup,
			Message:    rec.info.Detail,
		}
	}

	dev, err := s.g.ensureOpen(ctx, rec.info.ID)
	if err != nil {
		if errors.Is(err, driver.ErrOffline) {
			return errRes("device_offline", err.Error())
		}
		return ActionResult{
			Status:     StatusDeviceNeedsSet,
			DeviceID:   rec.info.ID,
			DeviceName: rec.info.Name,
			Setup:      "pair",
			Message:    err.Error(),
		}
	}

	scr, err := dev.Observe(ctx, driver.ObserveOptions{VisibleOnly: true})
	if err != nil {
		return mapDriverError(rec.info, err)
	}
	s.g.assignRefs(rec.info.ID, &scr)
	s.g.storeLastScreen(rec.info.ID, scr)

	if scr.Locked {
		return ActionResult{
			Status:     StatusDeviceLocked,
			DeviceID:   rec.info.ID,
			DeviceName: rec.info.Name,
			Message:    "Phone is locked; unlock the phone or call phone_handoff",
		}
	}

	if v := s.g.evaluatePolicy(policy.ActionContext{
		Tool:          "phone_observe",
		Screen:        scr,
		ReadOnly:      req.ReadOnly,
		AppAllowlist:  req.Apps,
		UnblockedApps: rec.lease.unblockedApps,
	}); v.Decision == policy.Deny && v.Rule == "blocked_app" {
		s.g.storeLastShot(rec.info.ID, nil)
		return ActionResult{
			Status:     StatusSettled,
			DeviceID:   rec.info.ID,
			DeviceName: rec.info.Name,
			ScreenText: fmt.Sprintf("screen %.0fx%.0f · app: blocked app", scr.Width, scr.Height),
		}
	}

	if s.g.history != nil && !screenHasSensitive(scr) {
		if shot, _, err := dev.Screenshot(ctx, driver.ScreenshotOptions{Format: "jpeg"}); err == nil {
			s.g.storeLastShot(rec.info.ID, shot)
		}
	}

	return ActionResult{
		Status:     StatusSettled,
		DeviceID:   rec.info.ID,
		DeviceName: rec.info.Name,
		ScreenText: screen.Render(scr),
	}
}

// Release ends the agent's lease on device (or all devices held by the session when device == "").
func (s *Session) Release(_ context.Context, device, outcome, summary string) ActionResult {
	if device == "" {
		count := s.g.releaseSessionLeases(s.id)
		if count == 0 {
			return errRes("invalid_argument", "no device held by this session")
		}
		return ActionResult{
			Status:  StatusSettled,
			Message: fmt.Sprintf("Released %d device(s) (%s): %s", count, outcome, summary),
		}
	}
	rec, err := s.g.resolveHeld(s.id, device)
	if err != nil {
		return *err
	}
	s.g.endLease(rec.info.ID, outcome)
	return ActionResult{
		Status:     StatusSettled,
		DeviceID:   rec.info.ID,
		DeviceName: rec.info.Name,
		Message:    fmt.Sprintf("Task released (%s)", outcome),
	}
}

// Observe reads the current screen (and optional JPEG screenshot).
func (s *Session) Observe(ctx context.Context, device string, wantScreenshot bool) ActionResult {
	rec, dev, errOut := s.preflight(ctx, device, false)
	if errOut != nil {
		return *errOut
	}
	scr, err := dev.Observe(ctx, driver.ObserveOptions{VisibleOnly: true})
	if err != nil {
		return mapDriverError(rec.info, err)
	}
	s.g.assignRefs(rec.info.ID, &scr)
	s.g.storeLastScreen(rec.info.ID, scr)
	if scr.Locked {
		return ActionResult{
			Status:     StatusDeviceLocked,
			DeviceID:   rec.info.ID,
			DeviceName: rec.info.Name,
			Message:    "Phone is locked",
		}
	}
	if v := s.g.evaluatePolicy(policy.ActionContext{
		Tool:          "phone_observe",
		Screen:        scr,
		UnblockedApps: rec.lease.unblockedApps,
	}); v.Decision == policy.Deny && v.Rule == "blocked_app" {
		s.g.storeLastShot(rec.info.ID, nil)
		return ActionResult{
			Status:     StatusSettled,
			DeviceID:   rec.info.ID,
			DeviceName: rec.info.Name,
			ScreenText: fmt.Sprintf("screen %.0fx%.0f · app: blocked app", scr.Width, scr.Height),
		}
	}

	res := ActionResult{
		Status:     StatusSettled,
		DeviceID:   rec.info.ID,
		DeviceName: rec.info.Name,
		ScreenText: screen.Render(scr),
	}
	if wantScreenshot {
		if img, mime, err := dev.Screenshot(ctx, driver.ScreenshotOptions{Format: "jpeg"}); err == nil {
			res.Screenshot = img
			res.MimeType = mime
			if !screenHasSensitive(scr) {
				s.g.storeLastShot(rec.info.ID, img)
			}
		}
	}
	return res
}

// TapParams configures Session.Tap.
type TapParams struct {
	Device     string
	Ref        int
	X, Y       float64
	HasCoords  bool
	LongPress  bool
	DoubleTap  bool
	Intent     string
	ApprovalID string
}

// Tap taps a ref or coordinate point after running policy and approval checks.
func (s *Session) Tap(ctx context.Context, p TapParams) ActionResult {
	rec, dev, prevScr, errOut := s.preflightWithScreen(ctx, p.Device)
	if errOut != nil {
		return *errOut
	}
	var target *screen.Element
	pt := screen.Point{X: p.X, Y: p.Y}
	if p.Ref > 0 {
		el, ok := s.g.resolveRef(rec.info.ID, p.Ref)
		if !ok {
			return errRes("not_found", fmt.Sprintf("ref [%d] not found on current screen; observe again", p.Ref))
		}
		if !el.HasFrame {
			return errRes("not_found", fmt.Sprintf("ref [%d] has no tappable frame", p.Ref))
		}
		target = &el
		pt = el.Frame.Center()
	} else if !p.HasCoords {
		return errRes("invalid_argument", "tap requires ref or x,y coordinates")
	} else {
		// Even on raw coordinate taps, resolve the smallest interactive element under (x,y)
		// so policy rules (payments, deletions, send_message) cannot be bypassed by coordinates.
		target = elementAtPoint(prevScr, pt)
	}

	actCtx := policy.ActionContext{
		Tool:          "phone_tap",
		Screen:        prevScr,
		Target:        target,
		ReadOnly:      rec.lease.readOnly,
		AppAllowlist:  rec.lease.apps,
		TaskAllowed:   rec.lease.taskAllowed,
		UnblockedApps: rec.lease.unblockedApps,
	}
	targetLabel := fmt.Sprintf("(%.0f,%.0f)", pt.X, pt.Y)
	if target != nil && target.Label != "" {
		targetLabel = target.Label
	}
	argsForHash := p
	argsForHash.ApprovalID = ""
	if gateOut := s.gatePolicyAndApproval(ctx, rec, dev, actCtx, p.ApprovalID, p.Intent, targetLabel, argsForHash); gateOut != nil {
		if gateOut.Status == StatusBlockedByPolicy || gateOut.Status == StatusApprovalDenied {
			s.recordOutcomeStep(rec, "phone_tap", targetLabel, *gateOut)
		}
		return *gateOut
	}

	if err := dev.Tap(ctx, pt, driver.TapOptions{LongPress: p.LongPress, DoubleTap: p.DoubleTap}); err != nil {
		return mapUncertainError(rec.info, err)
	}
	return s.observeAfterAction(ctx, rec, dev, prevScr, "phone_tap", targetLabel)
}

// TypeParams configures Session.Type.
type TypeParams struct {
	Device     string
	Text       string
	Ref        int
	Clear      bool
	Submit     bool
	Intent     string
	ApprovalID string
}

// Type enters text into the focused field (or ref) after credential/policy checks.
func (s *Session) Type(ctx context.Context, p TypeParams) ActionResult {
	if p.Text == "" {
		return errRes("invalid_argument", "text is required")
	}
	rec, dev, prevScr, errOut := s.preflightWithScreen(ctx, p.Device)
	if errOut != nil {
		return *errOut
	}
	var target *screen.Element
	if p.Ref > 0 {
		el, ok := s.g.resolveRef(rec.info.ID, p.Ref)
		if !ok {
			return errRes("not_found", fmt.Sprintf("ref [%d] not found on current screen", p.Ref))
		}
		target = &el
	}

	actCtx := policy.ActionContext{
		Tool:          "phone_type",
		Screen:        prevScr,
		Target:        target,
		Text:          p.Text,
		Submit:        p.Submit,
		ReadOnly:      rec.lease.readOnly,
		AppAllowlist:  rec.lease.apps,
		TaskAllowed:   rec.lease.taskAllowed,
		UnblockedApps: rec.lease.unblockedApps,
	}
	argsForHash := p
	argsForHash.ApprovalID = ""
	if gateOut := s.gatePolicyAndApproval(ctx, rec, dev, actCtx, p.ApprovalID, p.Intent, "text field", argsForHash); gateOut != nil {
		if gateOut.Status == StatusBlockedByPolicy || gateOut.Status == StatusApprovalDenied {
			s.recordOutcomeStep(rec, "phone_type", "text field", *gateOut)
		}
		return *gateOut
	}

	if p.Ref > 0 && target != nil && target.HasFrame && !target.Focused {
		if err := dev.Tap(ctx, target.Frame.Center(), driver.TapOptions{}); err != nil {
			return mapUncertainError(rec.info, err)
		}
	}
	if err := dev.Type(ctx, p.Text, driver.TypeOptions{Clear: p.Clear, Submit: p.Submit}); err != nil {
		return mapUncertainError(rec.info, err)
	}
	return s.observeAfterAction(ctx, rec, dev, prevScr, "phone_type", screen.MaskSensitiveText(p.Text))
}

// SwipeParams configures Session.Swipe.
type SwipeParams struct {
	Device     string
	Direction  string
	From, To   screen.Point
	HasCoords  bool
	DurationMS int
	Intent     string
	ApprovalID string
}

// Swipe executes a directional or coordinate swipe.
func (s *Session) Swipe(ctx context.Context, p SwipeParams) ActionResult {
	rec, dev, prevScr, errOut := s.preflightWithScreen(ctx, p.Device)
	if errOut != nil {
		return *errOut
	}

	from, to := p.From, p.To
	if !p.HasCoords {
		w := prevScr.Width
		h := prevScr.Height
		if w <= 0 {
			w = 400
		}
		if h <= 0 {
			h = 840
		}
		cx, cy := w/2, h/2
		switch strings.ToLower(p.Direction) {
		case "up":
			from, to = screen.Point{X: cx, Y: h * 0.72}, screen.Point{X: cx, Y: h * 0.28}
		case "down":
			from, to = screen.Point{X: cx, Y: h * 0.28}, screen.Point{X: cx, Y: h * 0.72}
		case "left":
			from, to = screen.Point{X: w * 0.80, Y: cy}, screen.Point{X: w * 0.20, Y: cy}
		case "right":
			from, to = screen.Point{X: w * 0.20, Y: cy}, screen.Point{X: w * 0.80, Y: cy}
		default:
			return errRes("invalid_argument", "swipe needs direction (up|down|left|right) or from/to")
		}
	}

	actCtx := policy.ActionContext{
		Tool:          "phone_swipe",
		Screen:        prevScr,
		ReadOnly:      rec.lease.readOnly,
		AppAllowlist:  rec.lease.apps,
		TaskAllowed:   rec.lease.taskAllowed,
		UnblockedApps: rec.lease.unblockedApps,
	}
	argsForHash := p
	argsForHash.ApprovalID = ""
	if gateOut := s.gatePolicyAndApproval(ctx, rec, dev, actCtx, p.ApprovalID, p.Intent, "swipe", argsForHash); gateOut != nil {
		if gateOut.Status == StatusBlockedByPolicy || gateOut.Status == StatusApprovalDenied {
			s.recordOutcomeStep(rec, "phone_swipe", p.Direction, *gateOut)
		}
		return *gateOut
	}
	if err := dev.Swipe(ctx, from, to, p.DurationMS); err != nil {
		return mapUncertainError(rec.info, err)
	}
	return s.observeAfterAction(ctx, rec, dev, prevScr, "phone_swipe", p.Direction)
}

// Key presses a device key such as home or back.
func (s *Session) Key(ctx context.Context, device string, k driver.Key, intent, approvalID string) ActionResult {
	rec, dev, prevScr, errOut := s.preflightWithScreen(ctx, device)
	if errOut != nil {
		return *errOut
	}
	actCtx := policy.ActionContext{
		Tool:          "phone_key",
		Screen:        prevScr,
		ReadOnly:      rec.lease.readOnly,
		AppAllowlist:  rec.lease.apps,
		TaskAllowed:   rec.lease.taskAllowed,
		UnblockedApps: rec.lease.unblockedApps,
	}
	if gateOut := s.gatePolicyAndApproval(ctx, rec, dev, actCtx, approvalID, intent, string(k), k); gateOut != nil {
		if gateOut.Status == StatusBlockedByPolicy || gateOut.Status == StatusApprovalDenied {
			s.recordOutcomeStep(rec, "phone_key", string(k), *gateOut)
		}
		return *gateOut
	}
	if err := dev.Key(ctx, k); err != nil {
		return mapUncertainError(rec.info, err)
	}
	return s.observeAfterAction(ctx, rec, dev, prevScr, "phone_key", string(k))
}

// Launch opens an application by name or bundle ID.
func (s *Session) Launch(ctx context.Context, device, app, intent, approvalID string) ActionResult {
	if strings.TrimSpace(app) == "" {
		return errRes("invalid_argument", "app is required")
	}
	rec, dev, prevScr, errOut := s.preflightWithScreen(ctx, device)
	if errOut != nil {
		return *errOut
	}
	actCtx := policy.ActionContext{
		Tool:          "phone_launch",
		Screen:        prevScr,
		LaunchApp:     app,
		ReadOnly:      rec.lease.readOnly,
		AppAllowlist:  rec.lease.apps,
		TaskAllowed:   rec.lease.taskAllowed,
		UnblockedApps: rec.lease.unblockedApps,
	}
	if gateOut := s.gatePolicyAndApproval(ctx, rec, dev, actCtx, approvalID, intent, app, app); gateOut != nil {
		if gateOut.Status == StatusBlockedByPolicy || gateOut.Status == StatusApprovalDenied {
			s.recordOutcomeStep(rec, "phone_launch", app, *gateOut)
		}
		return *gateOut
	}
	if err := dev.LaunchApp(ctx, app); err != nil {
		return mapDriverError(rec.info, err)
	}
	return s.observeAfterAction(ctx, rec, dev, prevScr, "phone_launch", app)
}

// Apps lists installed apps visible to the session.
func (s *Session) Apps(ctx context.Context, device, query string) ActionResult {
	rec, dev, errOut := s.preflight(ctx, device, false)
	if errOut != nil {
		return *errOut
	}
	apps, err := dev.ListApps(ctx)
	if err != nil {
		return mapDriverError(rec.info, err)
	}
	q := strings.ToLower(strings.TrimSpace(query))
	var lines []string
	for _, a := range apps {
		if v := s.g.evaluatePolicy(policy.ActionContext{
			Tool:          "phone_launch",
			LaunchApp:     a.BundleID,
			AppAllowlist:  rec.lease.apps,
			UnblockedApps: rec.lease.unblockedApps,
		}); v.Decision == policy.Deny {
			continue
		}
		if q != "" && !strings.Contains(strings.ToLower(a.Name), q) && !strings.Contains(strings.ToLower(a.BundleID), q) {
			continue
		}
		lines = append(lines, fmt.Sprintf("%s (%s)", a.Name, a.BundleID))
	}
	return ActionResult{
		Status:     StatusSettled,
		DeviceID:   rec.info.ID,
		DeviceName: rec.info.Name,
		ScreenText: strings.Join(lines, "\n"),
	}
}

// Batch runs multiple non-risky steps via BatchRunner (when supported) or sequentially.
func (s *Session) Batch(ctx context.Context, device string, steps []driver.BatchStep) ActionResult {
	if len(steps) == 0 {
		return errRes("invalid_argument", "steps cannot be empty")
	}
	rec, dev, prevScr, errOut := s.preflightWithScreen(ctx, device)
	if errOut != nil {
		return *errOut
	}
	// Check policy on every step before batch execution.
	for i, step := range steps {
		v := s.g.evaluatePolicy(policy.ActionContext{
			Tool:          "phone_" + step.Method,
			Screen:        prevScr,
			ReadOnly:      rec.lease.readOnly,
			AppAllowlist:  rec.lease.apps,
			TaskAllowed:   rec.lease.taskAllowed,
			UnblockedApps: rec.lease.unblockedApps,
		})
		if v.Decision != policy.Allow {
			return ActionResult{
				Status:     StatusBlockedByPolicy,
				DeviceID:   rec.info.ID,
				DeviceName: rec.info.Name,
				Rule:       v.Rule,
				Message:    fmt.Sprintf("batch stopped at step %d (%s): %s", i, step.Method, v.Reason),
			}
		}
	}
	if br, ok := dev.(driver.BatchRunner); ok {
		res, err := br.RunBatch(ctx, steps)
		if err != nil {
			return mapUncertainError(rec.info, err)
		}
		obs := s.observeAfterAction(ctx, rec, dev, prevScr, "phone_batch", fmt.Sprintf("%d steps", len(steps)))
		obs.Message = fmt.Sprintf("Batch completed %d/%d steps. %s", res.Completed, len(steps), res.Summary)
		return obs
	}
	return errRes("unsupported", "device driver does not support batch execution")
}

// RequestApproval lets an agent explicitly request human confirmation before an action.
func (s *Session) RequestApproval(ctx context.Context, device, summary, details, approvalID string) ActionResult {
	if strings.TrimSpace(summary) == "" {
		return errRes("invalid_argument", "summary is required")
	}
	rec, dev, errOut := s.preflight(ctx, device, false)
	if errOut != nil {
		return *errOut
	}
	shot, _, _ := dev.Screenshot(ctx, driver.ScreenshotOptions{Format: "jpeg"})
	req := approval.Request{
		SessionID:      s.id,
		DeviceID:       rec.info.ID,
		DeviceName:     rec.info.Name,
		LeaseGen:       rec.leaseGen,
		TaskID:         rec.lease.taskID,
		TaskName:       rec.lease.taskName,
		Tool:           "phone_request_approval",
		Rule:           "agent_request",
		Intent:         details,
		Summary:        summary,
		ScreenshotJPEG: shot,
		ArgsHash:       hashArgs(summary + "|" + details),
	}
	out := s.g.approvals.Request(ctx, approvalID, req)
	if s.g.history != nil && out.ApprovalID != "" && approvalID == "" {
		_ = s.g.history.RecordApproval(history.ApprovalRecord{
			ID:       out.ApprovalID,
			TaskID:   rec.lease.taskID,
			DeviceID: rec.info.ID,
			Rule:     "agent_request",
			Title:    summary,
			Summary:  summary,
			Decision: string(out.Status),
			Note:     out.Note,
		})
	}
	return s.outcomeToResult(rec, out, "")
}

// Handoff waits until the human hands control back after a TakeOver/pause.
func (s *Session) Handoff(ctx context.Context, device, reason string) ActionResult {
	rec, errOut := s.g.resolveHeld(s.id, device)
	if errOut != nil {
		return *errOut
	}
	waitCh := s.g.waitHandBack(rec.info.ID)
	if waitCh != nil {
		s.g.events.Emit(Event{
			Type:     "device.handoff_requested",
			DeviceID: rec.info.ID,
			TaskID:   rec.lease.taskID,
			Detail:   reason,
		})
		select {
		case <-waitCh:
		case <-ctx.Done():
			return errRes("internal", ctx.Err().Error())
		}
	}
	return s.Observe(ctx, rec.info.ID, false)
}

// Extended dispatches the optional Pinky capabilities through the same lease,
// policy, approval, and settle pipeline as the core tools.
func (s *Session) Extended(ctx context.Context, tool, device string, args map[string]any) ActionResult {
	rec, dev, scr, errOut := s.preflightWithScreen(ctx, device)
	if errOut != nil {
		return *errOut
	}
	act := policy.ActionContext{Tool: tool, Screen: scr, ReadOnly: rec.lease.readOnly, AppAllowlist: rec.lease.apps, TaskAllowed: rec.lease.taskAllowed, UnblockedApps: rec.lease.unblockedApps}
	approvalID, _ := args["approval_id"].(string)
	intent, _ := args["intent"].(string)
	if out := s.gatePolicyAndApproval(ctx, rec, dev, act, approvalID, intent, tool, args); out != nil {
		return *out
	}
	result := ActionResult{Status: StatusSettled, DeviceID: rec.info.ID, DeviceName: rec.info.Name}
	switch tool {
	case "phone_pinch":
		x, ok := dev.(driver.Pincher)
		if !ok {
			return extUnsupported(result, "pinch")
		}
		center := screen.Point{X: numberArg(args, "x"), Y: numberArg(args, "y")}
		if err := x.Pinch(ctx, driver.Pinch{Center: center, From: int(numberArg(args, "from")), To: int(numberArg(args, "to")), Duration: time.Duration(int(numberArg(args, "duration_ms"))) * time.Millisecond}); err != nil {
			return mapUncertainError(rec.info, err)
		}
	case "phone_drag":
		x, ok := dev.(driver.Dragger)
		if !ok {
			return extUnsupported(result, "drag")
		}
		from := screen.Point{X: numberArg(args, "from_x"), Y: numberArg(args, "from_y")}
		to := screen.Point{X: numberArg(args, "to_x"), Y: numberArg(args, "to_y")}
		if err := x.Drag(ctx, driver.Drag{From: from, Stops: []driver.DragStop{{Point: to, Move: time.Duration(int(numberArg(args, "duration_ms"))) * time.Millisecond}}}); err != nil {
			return mapUncertainError(rec.info, err)
		}
	case "phone_read_list":
		var value any
		if x, ok := dev.(driver.ListReader); ok {
			v, err := x.ReadList(ctx, stringArg(args, "query"))
			if err != nil {
				return mapUncertainError(rec.info, err)
			}
			value = v
		} else {
			value = scr
		}
		raw, _ := json.Marshal(value)
		result.ScreenText = string(raw)
		return result
	case "phone_wait_for":
		d := time.Duration(int(numberArg(args, "timeout_ms"))) * time.Millisecond
		if d <= 0 {
			d = 5 * time.Second
		}
		if x, ok := dev.(driver.Waiter); ok {
			found, err := x.WaitFor(ctx, stringArg(args, "query"), d)
			if err != nil {
				return mapUncertainError(rec.info, err)
			}
			result.ScreenText = fmt.Sprintf("found=%t", found)
			return result
		}
		deadline := time.Now().Add(d)
		query := strings.ToLower(stringArg(args, "query"))
		for time.Now().Before(deadline) {
			curr, err := dev.Observe(ctx, driver.ObserveOptions{IncludeOCR: true})
			if err != nil {
				return mapUncertainError(rec.info, err)
			}
			raw, _ := json.Marshal(curr)
			if strings.Contains(strings.ToLower(string(raw)), query) {
				result.ScreenText = "found=true"
				return result
			}
			time.Sleep(100 * time.Millisecond)
		}
		result.ScreenText = "found=false"
		return result
	case "phone_files":
		x, ok := dev.(driver.Files)
		if !ok {
			return extUnsupported(result, "files")
		}
		value, err := x.ListFiles(ctx)
		if err != nil {
			return mapUncertainError(rec.info, err)
		}
		raw, _ := json.Marshal(value)
		result.ScreenText = string(raw)
		return result
	case "phone_app":
		x, ok := dev.(driver.AppManager)
		if !ok {
			return extUnsupported(result, "app manager")
		}
		action := stringArg(args, "action")
		var err error
		if action == "install" {
			err = x.AppInstall(ctx, stringSliceArg(args, "paths"))
		} else {
			err = x.AppManage(ctx, stringArg(args, "id"), action)
		}
		if err != nil {
			return mapUncertainError(rec.info, err)
		}
	case "phone_logs":
		x, ok := dev.(driver.Logger)
		if !ok {
			return extUnsupported(result, "logs")
		}
		value, err := x.Logs(ctx, stringArg(args, "app"))
		if err != nil {
			return mapUncertainError(rec.info, err)
		}
		result.ScreenText = value
		return result
	case "phone_traffic":
		x, ok := dev.(driver.TrafficController)
		if !ok {
			return extUnsupported(result, "traffic")
		}
		if err := x.Traffic(ctx, boolArg(args, "on")); err != nil {
			return mapUncertainError(rec.info, err)
		}
	case "phone_device":
		x, ok := dev.(driver.DeviceSettings)
		if !ok {
			return extUnsupported(result, "device settings")
		}
		settings, _ := args["settings"].(map[string]any)
		if err := x.DeviceSettings(ctx, settings); err != nil {
			return mapUncertainError(rec.info, err)
		}
	}
	return s.observeAfterAction(ctx, rec, dev, scr, tool, tool)
}

func extUnsupported(result ActionResult, name string) ActionResult {
	result.Status = StatusError
	result.ErrorCode = "unsupported"
	result.Message = name + " is unsupported by this device"
	return result
}
func numberArg(args map[string]any, key string) float64 { v, _ := args[key].(float64); return v }
func stringArg(args map[string]any, key string) string  { v, _ := args[key].(string); return v }
func boolArg(args map[string]any, key string) bool      { v, _ := args[key].(bool); return v }
func stringSliceArg(args map[string]any, key string) []string {
	raw, _ := args[key].([]any)
	out := make([]string, 0, len(raw))
	for _, v := range raw {
		if s, ok := v.(string); ok {
			out = append(out, s)
		}
	}
	return out
}

func (s *Session) preflight(ctx context.Context, device string, _ bool) (*deviceRecord, driver.Device, *ActionResult) {
	rec, errOut := s.g.resolveHeld(s.id, device)
	if errOut != nil {
		return nil, nil, errOut
	}
	if rec.stoppedFor[s.id] {
		r := ActionResult{Status: StatusStopped, DeviceID: rec.info.ID, DeviceName: rec.info.Name, Message: "Task stopped by user"}
		return nil, nil, &r
	}
	if rec.tookOver {
		status := StatusPaused
		if !rec.takeOverReported[s.id] {
			status = StatusUserTookOver
			rec.takeOverReported[s.id] = true
		}
		r := ActionResult{Status: status, DeviceID: rec.info.ID, DeviceName: rec.info.Name, Message: "Person is operating the phone; call phone_handoff"}
		return nil, nil, &r
	}
	dev, err := s.g.ensureOpen(ctx, rec.info.ID)
	if err != nil {
		r := mapDriverError(rec.info, err)
		return nil, nil, &r
	}
	return rec, dev, nil
}

func (s *Session) preflightWithScreen(ctx context.Context, device string) (*deviceRecord, driver.Device, screen.Screen, *ActionResult) {
	rec, dev, errOut := s.preflight(ctx, device, true)
	if errOut != nil {
		return nil, nil, screen.Screen{}, errOut
	}
	scr := s.g.lastScreen(rec.info.ID)
	if scr.Width == 0 {
		obs, err := dev.Observe(ctx, driver.ObserveOptions{VisibleOnly: true})
		if err != nil {
			r := mapDriverError(rec.info, err)
			return nil, nil, screen.Screen{}, &r
		}
		s.g.assignRefs(rec.info.ID, &obs)
		s.g.storeLastScreen(rec.info.ID, obs)
		scr = obs
	}
	if scr.Locked {
		r := ActionResult{Status: StatusDeviceLocked, DeviceID: rec.info.ID, DeviceName: rec.info.Name, Message: "Phone is locked"}
		return nil, nil, screen.Screen{}, &r
	}
	return rec, dev, scr, nil
}

func (s *Session) gatePolicyAndApproval(
	ctx context.Context,
	rec *deviceRecord,
	dev driver.Device,
	actCtx policy.ActionContext,
	approvalID, intent, targetLabel string,
	rawArgs any,
) *ActionResult {
	v := s.g.evaluatePolicy(actCtx)
	switch v.Decision {
	case policy.Allow:
		return nil
	case policy.Deny:
		r := ActionResult{
			Status:     StatusBlockedByPolicy,
			DeviceID:   rec.info.ID,
			DeviceName: rec.info.Name,
			Rule:       v.Rule,
			Message:    v.Reason,
		}
		return &r
	case policy.Ask:
		var shot []byte
		if img, _, err := dev.Screenshot(ctx, driver.ScreenshotOptions{Format: "jpeg"}); err == nil {
			shot = img
		}
		summary := v.Reason
		if intent != "" {
			summary = intent
		}
		out := s.g.approvals.Request(ctx, approvalID, approval.Request{
			SessionID:      s.id,
			DeviceID:       rec.info.ID,
			DeviceName:     rec.info.Name,
			LeaseGen:       rec.leaseGen,
			TaskID:         rec.lease.taskID,
			TaskName:       rec.lease.taskName,
			Tool:           actCtx.Tool,
			Rule:           v.Rule,
			Kind:           v.Kind,
			Intent:         intent,
			Summary:        summary,
			TargetLabel:    targetLabel,
			ScreenshotJPEG: shot,
			ArgsHash:       hashArgs(rawArgs),
		})
		if s.g.history != nil && out.ApprovalID != "" && approvalID == "" {
			_ = s.g.history.RecordApproval(history.ApprovalRecord{
				ID:       out.ApprovalID,
				TaskID:   rec.lease.taskID,
				DeviceID: rec.info.ID,
				Rule:     v.Rule,
				Title:    targetLabel,
				Summary:  summary,
				Decision: string(out.Status),
				Note:     out.Note,
			})
		}
		if out.Status == approval.StatusApproved {
			if out.Decision == approval.DecisionAllowForTask && v.Kind != "" {
				s.g.grantTaskKind(rec.info.ID, v.Kind)
			}
			// Stale-screen check: verify foreground app did not switch while waiting.
			curr, err := dev.Observe(ctx, driver.ObserveOptions{VisibleOnly: true})
			if err == nil && curr.BundleID != "" && actCtx.Screen.BundleID != "" && curr.BundleID != actCtx.Screen.BundleID {
				s.g.assignRefs(rec.info.ID, &curr)
				s.g.storeLastScreen(rec.info.ID, curr)
				r := ActionResult{
					Status:     StatusStale,
					DeviceID:   rec.info.ID,
					DeviceName: rec.info.Name,
					Message:    "Screen changed while awaiting approval; nothing was done",
					ScreenText: screen.Render(curr),
				}
				return &r
			}
			return nil
		}
		r := s.outcomeToResult(rec, out, v.Rule)
		return &r
	}
	return nil
}

func (s *Session) outcomeToResult(rec *deviceRecord, out approval.Outcome, rule string) ActionResult {
	switch out.Status {
	case approval.StatusPending:
		return ActionResult{
			Status:     StatusApprovalPending,
			DeviceID:   rec.info.ID,
			DeviceName: rec.info.Name,
			ApprovalID: out.ApprovalID,
			Rule:       rule,
			Message:    "Waiting for human approval; repeat the same call with approval_id",
		}
	case approval.StatusDenied, approval.StatusExpired, approval.StatusWithdrawn:
		return ActionResult{
			Status:     StatusApprovalDenied,
			DeviceID:   rec.info.ID,
			DeviceName: rec.info.Name,
			Rule:       rule,
			Note:       out.Note,
			Message:    "Action denied or timed out",
		}
	case approval.StatusApproved:
		return ActionResult{
			Status:     StatusSettled,
			DeviceID:   rec.info.ID,
			DeviceName: rec.info.Name,
			Note:       out.Note,
			Message:    "Approved",
		}
	default:
		return errRes("internal", "unexpected approval state")
	}
}

func (s *Session) observeAfterAction(ctx context.Context, rec *deviceRecord, dev driver.Device, prevScr screen.Screen, tool, argsSummary string) ActionResult {
	started := time.Now()
	idx := s.g.bumpTaskStep(rec.info.ID)
	beforeShot := s.g.lastShot(rec.info.ID)

	curr, err := dev.Observe(ctx, driver.ObserveOptions{VisibleOnly: true})
	if err != nil {
		out := mapUncertainError(rec.info, err)
		s.g.recordHistoryStep(rec.lease.taskID, idx, tool, argsSummary, string(out.Status), out.Message, "", beforeShot, nil, false, started)
		return out
	}
	s.g.assignRefs(rec.info.ID, &curr)
	s.g.storeLastScreen(rec.info.ID, curr)

	if curr.Locked {
		s.g.storeLastShot(rec.info.ID, nil)
		out := ActionResult{
			Status:     StatusDeviceLocked,
			DeviceID:   rec.info.ID,
			DeviceName: rec.info.Name,
			Message:    "Phone locked after action",
		}
		s.g.recordHistoryStep(rec.lease.taskID, idx, tool, argsSummary, string(out.Status), out.Message, "", nil, nil, true, started)
		return out
	}
	if v := s.g.evaluatePolicy(policy.ActionContext{
		Tool:          "phone_observe",
		Screen:        curr,
		UnblockedApps: rec.lease.unblockedApps,
	}); v.Decision == policy.Deny && v.Rule == "blocked_app" {
		s.g.storeLastShot(rec.info.ID, nil)
		text := fmt.Sprintf("screen %.0fx%.0f · app: blocked app", curr.Width, curr.Height)
		s.g.recordHistoryStep(rec.lease.taskID, idx, tool, argsSummary, string(StatusSettled), "blocked app", text, nil, nil, true, started)
		return ActionResult{
			Status:     StatusSettled,
			DeviceID:   rec.info.ID,
			DeviceName: rec.info.Name,
			ScreenText: text,
		}
	}

	diffText := screen.Diff(prevScr, curr)
	sensitive := screenHasSensitive(prevScr) || screenHasSensitive(curr) || strings.Contains(strings.ToLower(curr.AppName), "password")
	var afterShot []byte
	if s.g.history != nil && !sensitive {
		if shot, _, err := dev.Screenshot(ctx, driver.ScreenshotOptions{Format: "jpeg"}); err == nil {
			afterShot = shot
			s.g.storeLastShot(rec.info.ID, shot)
		}
	} else if sensitive {
		s.g.storeLastShot(rec.info.ID, nil)
	}
	s.g.recordHistoryStep(rec.lease.taskID, idx, tool, argsSummary, string(StatusSettled), "", diffText, beforeShot, afterShot, sensitive, started)

	return ActionResult{
		Status:     StatusSettled,
		DeviceID:   rec.info.ID,
		DeviceName: rec.info.Name,
		ScreenText: diffText,
	}
}

func (s *Session) recordOutcomeStep(rec *deviceRecord, tool, argsSummary string, res ActionResult) {
	if s.g.history == nil || rec == nil || rec.lease == nil {
		return
	}
	idx := s.g.bumpTaskStep(rec.info.ID)
	s.g.recordHistoryStep(rec.lease.taskID, idx, tool, argsSummary, string(res.Status), res.Message, res.ScreenText, nil, nil, res.Status == StatusBlockedByPolicy, time.Now())
}

func screenHasSensitive(scr screen.Screen) bool {
	for _, el := range scr.Elements {
		if el.Sensitive {
			return true
		}
	}
	return false
}

func errRes(code, msg string) ActionResult {
	return ActionResult{Status: StatusError, ErrorCode: code, Message: msg}
}

func mapDriverError(info driver.Info, err error) ActionResult {
	switch {
	case errors.Is(err, driver.ErrOffline):
		return errRes("device_offline", err.Error())
	case errors.Is(err, driver.ErrPausedOwner):
		return ActionResult{Status: StatusPaused, DeviceID: info.ID, DeviceName: info.Name, Message: err.Error()}
	case errors.Is(err, driver.ErrLocked):
		return ActionResult{Status: StatusDeviceLocked, DeviceID: info.ID, DeviceName: info.Name, Message: err.Error()}
	case errors.Is(err, driver.ErrUnsupported):
		return errRes("unsupported", err.Error())
	default:
		return errRes("internal", err.Error())
	}
}

func mapUncertainError(info driver.Info, err error) ActionResult {
	if errors.Is(err, driver.ErrPausedOwner) {
		return ActionResult{Status: StatusPaused, DeviceID: info.ID, DeviceName: info.Name, Message: err.Error()}
	}
	return ActionResult{
		Status:     StatusUncertain,
		DeviceID:   info.ID,
		DeviceName: info.Name,
		Message:    fmt.Sprintf("Action may have executed (%v); observe before retrying", err),
	}
}

func elementAtPoint(scr screen.Screen, pt screen.Point) *screen.Element {
	var best *screen.Element
	bestArea := 0.0
	for i := range scr.Elements {
		el := &scr.Elements[i]
		if !el.HasFrame || strings.EqualFold(el.Role, "Application") || !el.Frame.Contains(pt) {
			continue
		}
		area := el.Frame.W * el.Frame.H
		if best == nil || area <= bestArea {
			best = el
			bestArea = area
		}
	}
	return best
}

func hashArgs(v any) string {
	raw, _ := json.Marshal(v)
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:8])
}

func newID(prefix string) string {
	return prefix + "_" + strings.ReplaceAll(uuid.NewString()[:8], "-", "")
}
