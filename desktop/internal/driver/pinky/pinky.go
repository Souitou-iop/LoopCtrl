// Package pinky adapts Pinky's desktopdriver facade to LoopCtrl Desktop's
// provider and device contracts.
package pinky

import (
	"bytes"
	"context"
	"encoding/json"
	"image"
	"image/jpeg"
	"image/png"
	"strings"
	"sync"
	"time"

	"github.com/DIYgod/pinky/pkg/desktopdriver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

type Options struct {
	DiskImageDir  string
	WiFiMux       bool
	RunDir        string
	HelperDir     string
	ReconnectWiFi bool
	VerifyWiFi    bool
	IdentityFile  string
}

type Provider struct {
	inner *desktopdriver.DesktopProvider
}

func NewProvider(opts Options) *Provider {
	return &Provider{inner: desktopdriver.NewDesktopProvider(
		desktopdriver.IOSOptions{DiskImageDir: opts.DiskImageDir, WiFiMux: opts.WiFiMux, RunDir: opts.RunDir, HelperDir: opts.HelperDir},
		desktopdriver.AndroidOptions{ReconnectWiFi: opts.ReconnectWiFi, VerifyWiFi: opts.VerifyWiFi, IdentityFile: opts.IdentityFile},
	)}
}

func (p *Provider) Name() string { return "pinky" }

func (p *Provider) Discover(ctx context.Context) ([]driver.Info, error) {
	items, err := p.inner.List(ctx)
	out := make([]driver.Info, 0, len(items))
	for _, item := range items {
		transport := driver.TransportLAN
		route := "pinky-wifi"
		if strings.EqualFold(item.Transport, "usb") {
			transport = driver.TransportUSB
			route = "pinky-usb"
		} else if strings.EqualFold(item.Transport, "wifi") {
			transport = driver.TransportWiFi
		}
		physicalID := item.UDID
		if physicalID == "" {
			physicalID = item.ID
		}
		caps := append([]string(nil), item.Capabilities...)
		out = append(out, driver.Info{
			ID: item.ID, PhysicalID: physicalID, Platform: driver.Platform(item.Platform),
			Name: item.Name, Model: item.Model, OSVersion: item.OSVersion,
			Transport: transport, Endpoint: "pinky://" + item.ID,
			State: driver.State(item.State), Detail: item.Detail, Capabilities: caps,
			Virtual: false, Route: route,
		})
	}
	return out, err
}

func (p *Provider) Open(ctx context.Context, id string) (driver.Device, error) {
	d, err := p.inner.Open(ctx, id)
	if err != nil {
		return nil, err
	}
	return &Device{inner: d}, nil
}

func (p *Provider) SetWiFi(on bool)       { p.inner.IOS.SetWiFi(on) }
func (p *Provider) UseOverWiFi(id string) { p.inner.IOS.UseOverWiFi(id) }
func (p *Provider) Forget(id string)      { p.inner.IOS.Forget(id) }
func (p *Provider) Remember(id string)    { p.inner.IOS.Remember(id) }
func (p *Provider) Disconnect(ctx context.Context, id string) error {
	return p.inner.IOS.Disconnect(ctx, id)
}

type Device struct {
	inner     desktopdriver.Device
	mu        sync.Mutex
	audioMode driver.AudioMode
}

func (d *Device) Info() driver.Info {
	m := d.inner.Info()
	tr := driver.TransportLAN
	route := "pinky-wifi"
	if strings.EqualFold(m.Transport, "usb") {
		tr, route = driver.TransportUSB, "pinky-usb"
	} else if strings.EqualFold(m.Transport, "wifi") {
		tr = driver.TransportWiFi
	}
	physicalID := m.UDID
	if physicalID == "" {
		physicalID = m.ID
	}
	return driver.Info{ID: m.ID, PhysicalID: physicalID, Platform: driver.Platform(m.Platform), Name: m.Name,
		Model: m.Model, OSVersion: m.OSVersion, Transport: tr, Endpoint: "pinky://" + m.ID,
		State: driver.State(m.State), Detail: m.Detail, Capabilities: append([]string(nil), m.Capabilities...), Route: route}
}

func (d *Device) Observe(ctx context.Context, opts driver.ObserveOptions) (screen.Screen, error) {
	res, err := d.inner.Observe(ctx, desktopdriver.ObserveOptions{OCR: opts.IncludeOCR})
	if err != nil {
		return screen.Screen{}, err
	}
	var out screen.Screen
	raw, err := json.Marshal(res.UI)
	if err == nil {
		_ = json.Unmarshal(raw, &out)
	}
	if out.Width == 0 || out.Height == 0 {
		if res.Screenshot != nil {
			out.Width, out.Height = float64(res.Screenshot.Bounds().Dx()), float64(res.Screenshot.Bounds().Dy())
		}
	}
	return out, nil
}

func encodeImage(img image.Image, format string) ([]byte, string, error) {
	var buf bytes.Buffer
	if strings.EqualFold(format, "png") {
		if err := png.Encode(&buf, img); err != nil {
			return nil, "", err
		}
		return buf.Bytes(), "image/png", nil
	}
	if err := jpeg.Encode(&buf, img, &jpeg.Options{Quality: 85}); err != nil {
		return nil, "", err
	}
	return buf.Bytes(), "image/jpeg", nil
}

func (d *Device) Screenshot(ctx context.Context, opts driver.ScreenshotOptions) ([]byte, string, error) {
	img, err := d.inner.Screenshot(ctx)
	if err != nil {
		return nil, "", err
	}
	format := opts.Format
	if format == "" {
		format = "jpeg"
	}
	return encodeImage(img, format)
}
func pt(p screen.Point) desktopdriver.Point { return desktopdriver.Point{X: int(p.X), Y: int(p.Y)} }
func (d *Device) Tap(ctx context.Context, p screen.Point, opts driver.TapOptions) error {
	if opts.DoubleTap {
		return d.inner.DoubleTap(ctx, pt(p))
	}
	if opts.LongPress {
		return d.inner.LongPress(ctx, pt(p))
	}
	return d.inner.Tap(ctx, pt(p))
}
func (d *Device) Swipe(ctx context.Context, a, b screen.Point, dur int) error {
	return d.inner.Swipe(ctx, pt(a), pt(b), time.Duration(dur)*time.Millisecond)
}
func (d *Device) Type(ctx context.Context, text string, opts driver.TypeOptions) error {
	return d.inner.Type(ctx, text)
}
func (d *Device) Key(ctx context.Context, k driver.Key) error     { return d.inner.Key(ctx, string(k)) }
func (d *Device) LaunchApp(ctx context.Context, app string) error { return d.inner.LaunchApp(ctx, app) }
func (d *Device) ListApps(ctx context.Context) ([]driver.AppInfo, error) {
	items, err := d.inner.ListApps(ctx)
	if err != nil {
		return nil, err
	}
	out := make([]driver.AppInfo, len(items))
	for i, a := range items {
		out[i] = driver.AppInfo{Name: a.Name, BundleID: a.ID}
	}
	return out, nil
}
func (d *Device) Touch(ctx context.Context, a driver.TouchAction, p screen.Point) error {
	return d.inner.Touch(ctx, string(a), pt(p))
}
func (d *Device) OpenStream(ctx context.Context, opts driver.StreamOptions) (driver.Stream, error) {
	s, err := d.inner.VideoStream(ctx, desktopdriver.VideoOptions{})
	if err != nil {
		return nil, err
	}
	return &videoStream{s: s, events: make(chan driver.StreamEvent, 32), done: make(chan struct{})}, nil
}
func (d *Device) Close() error { return d.inner.Close() }

func (d *Device) Pinch(ctx context.Context, p driver.Pinch) error {
	return d.inner.Pinch(ctx, pt(p.Center), p.From, p.To, p.Duration)
}
func (d *Device) Drag(ctx context.Context, drag driver.Drag) error {
	stops := make([]desktopdriver.Point, len(drag.Stops))
	for i, s := range drag.Stops {
		stops[i] = pt(s.Point)
	}
	var dur time.Duration
	if len(drag.Stops) > 0 {
		dur = drag.Stops[0].Move
	}
	return d.inner.Drag(ctx, pt(drag.From), stops, dur)
}
func (d *Device) ReadList(ctx context.Context, query string) (any, error) {
	return d.Observe(ctx, driver.ObserveOptions{IncludeOCR: true})
}
func (d *Device) WaitFor(ctx context.Context, query string, timeout time.Duration) (bool, error) {
	deadline := time.Now().Add(timeout)
	for {
		s, err := d.Observe(ctx, driver.ObserveOptions{IncludeOCR: true})
		if err != nil {
			return false, err
		}
		raw, _ := json.Marshal(s)
		if strings.Contains(strings.ToLower(string(raw)), strings.ToLower(query)) {
			return true, nil
		}
		if timeout <= 0 || time.Now().After(deadline) {
			return false, nil
		}
		select {
		case <-ctx.Done():
			return false, ctx.Err()
		case <-time.After(100 * time.Millisecond):
		}
	}
}
func (d *Device) AppInstall(ctx context.Context, paths []string) error {
	return d.inner.AppInstall(ctx, paths)
}
func (d *Device) AppManage(ctx context.Context, id, action string) error {
	return d.inner.AppManage(ctx, id, action)
}
func (d *Device) Logs(ctx context.Context, app string) (string, error) { return d.inner.Logs(ctx, app) }
func (d *Device) Traffic(ctx context.Context, on bool) error           { return d.inner.Traffic(ctx, on) }
func (d *Device) DeviceSettings(ctx context.Context, settings map[string]any) error {
	return d.inner.DeviceSettings(ctx, settings)
}

func (d *Device) AudioMode() driver.AudioMode {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.audioMode
}
func (d *Device) SetAudioMode(ctx context.Context, mode driver.AudioMode) error {
	if err := d.inner.SetAudioMode(ctx, desktopdriver.AudioMode(mode)); err != nil {
		return err
	}
	d.mu.Lock()
	d.audioMode = mode
	d.mu.Unlock()
	return nil
}
func (d *Device) AudioStream(ctx context.Context) (driver.AudioStream, error) {
	s, err := d.inner.AudioStream(ctx)
	if err != nil {
		return nil, err
	}
	return &audioStream{s: s, packets: make(chan driver.AudioPacket, 16)}, nil
}
func (d *Device) Unlock(ctx context.Context, pin string) error { return d.inner.Unlock(ctx, pin) }
func (d *Device) Wake(ctx context.Context) error               { return d.inner.Wake(ctx) }

type files struct{ f desktopdriver.Files }

func (f files) ListFiles(ctx context.Context) ([]string, error) {
	items, err := f.f.List(ctx)
	out := make([]string, len(items))
	for i := range items {
		out[i] = items[i].Path
	}
	return out, err
}
func (d *Device) ListFiles(ctx context.Context) ([]string, error) {
	f, err := d.inner.Files(ctx)
	if err != nil {
		return nil, err
	}
	return files{f}.ListFiles(ctx)
}

type videoStream struct {
	s      desktopdriver.VideoStream
	events chan driver.StreamEvent
	done   chan struct{}
	once   sync.Once
}

func (s *videoStream) Events() <-chan driver.StreamEvent { s.once.Do(s.start); return s.events }
func (s *videoStream) start() {
	go func() {
		defer close(s.events)
		defer close(s.done)
		for p := range s.s.Packets() {
			s.events <- driver.StreamEvent{Frame: &driver.StreamFrame{TimestampUS: uint64(p.PTS / time.Microsecond), Data: p.Data, Keyframe: p.KeyFrame}}
		}
	}()
}
func (s *videoStream) RequestKeyFrame(context.Context) error { return nil }
func (s *videoStream) Close() error                          { return s.s.Close() }

type audioStream struct {
	s       desktopdriver.AudioStream
	packets chan driver.AudioPacket
	once    sync.Once
}

func (s *audioStream) start() {
	go func() {
		defer close(s.packets)
		for p := range s.s.Packets() {
			s.packets <- driver.AudioPacket{PCM: p.PCM, PTS: p.PTS}
		}
	}()
}
func (s *audioStream) SampleRate() int                    { return s.s.SampleRate() }
func (s *audioStream) Channels() int                      { return s.s.Channels() }
func (s *audioStream) Packets() <-chan driver.AudioPacket { s.once.Do(s.start); return s.packets }
func (s *audioStream) Err() error                         { return s.s.Err() }
func (s *audioStream) Close() error                       { return s.s.Close() }

var _ driver.Provider = (*Provider)(nil)
var _ driver.Device = (*Device)(nil)
var _ driver.AudioController = (*Device)(nil)
