// Package fake provides a scripted simulated iOS device (iPhone 17 Pro (fake))
// so the gateway, policy engine, approvals, MCP server, and WebMirror can be
// tested and demonstrated end-to-end without physical hardware.
package fake

import (
	"context"
	"encoding/binary"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

// Minimal valid 1x1 JPEG bytes for screenshots and approval thumbnails.
var minimalJPEG = []byte{
	0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01,
	0x01, 0x01, 0x00, 0x48, 0x00, 0x48, 0x00, 0x00, 0xff, 0xdb, 0x00, 0x43,
	0x00, 0x03, 0x02, 0x02, 0x03, 0x02, 0x02, 0x03, 0x03, 0x03, 0x03, 0x04,
	0x03, 0x03, 0x04, 0x05, 0x08, 0x05, 0x05, 0x04, 0x04, 0x05, 0x0a, 0x07,
	0x07, 0x06, 0x08, 0x0c, 0x0a, 0x0c, 0x0c, 0x0b, 0x0a, 0x0b, 0x0b, 0x0d,
	0x0e, 0x12, 0x10, 0x0d, 0x0e, 0x11, 0x0e, 0x0b, 0x0b, 0x10, 0x16, 0x10,
	0x11, 0x13, 0x14, 0x15, 0x15, 0x15, 0x0c, 0x0f, 0x17, 0x18, 0x16, 0x14,
	0x18, 0x12, 0x14, 0x15, 0x14, 0xff, 0xc0, 0x00, 0x0b, 0x08, 0x00, 0x01,
	0x00, 0x01, 0x01, 0x01, 0x11, 0x00, 0xff, 0xc4, 0x00, 0x14, 0x00, 0x01,
	0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
	0x00, 0x00, 0x00, 0x03, 0xff, 0xc4, 0x00, 0x14, 0x10, 0x01, 0x00, 0x00,
	0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
	0x00, 0x00, 0xff, 0xda, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3f, 0x00,
	0x37, 0xff, 0xd9,
}

// Synthetic avcC + IDR access unit so WebCodecs/stream consumers get well-formed payloads.
var (
	fakeAVCC = []byte{
		0x01, 0x42, 0xe0, 0x1e, 0xff, 0xe1, 0x00, 0x09,
		0x67, 0x42, 0xe0, 0x1e, 0xda, 0x05, 0x82, 0x59, 0x00,
		0x01, 0x00, 0x04, 0x68, 0xce, 0x3c, 0x80,
	}
	fakeIDR = []byte{0x00, 0x00, 0x00, 0x04, 0x65, 0x88, 0x84, 0x21}
)

// Provider exposes scripted fake iPhones.
type Provider struct {
	mu      sync.Mutex
	devices map[string]*Device
}

// NewProvider creates a fake device provider with an "iPhone 17 Pro (fake)" device.
func NewProvider() *Provider {
	d := NewDevice("fake-iphone-17", "iPhone 17 Pro (fake)")
	return &Provider{
		devices: map[string]*Device{
			d.info.ID: d,
		},
	}
}

func (p *Provider) Name() string { return "fake" }

func (p *Provider) Discover(_ context.Context) ([]driver.Info, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	out := make([]driver.Info, 0, len(p.devices))
	for _, d := range p.devices {
		out = append(out, d.Info())
	}
	return out, nil
}

func (p *Provider) Open(_ context.Context, id string) (driver.Device, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	d, ok := p.devices[id]
	if !ok {
		return nil, fmt.Errorf("fake device %q not found", id)
	}
	return d, nil
}

// Device is a scripted simulated iPhone supporting WhatsApp, TradeShop, BankApp, and Login scenes.
type Device struct {
	info driver.Info

	mu          sync.Mutex
	scene       string // "home" | "whatsapp" | "tradeshop" | "bank" | "login"
	draft       string
	lastAction  string
	paidCount   int
	sentCount   int
	focusedRole string
}

// NewDevice creates a fake Device.
func NewDevice(id, name string) *Device {
	return &Device{
		info: driver.Info{
			ID:           id,
			Platform:     driver.PlatformIOS,
			Name:         name,
			Model:        "iPhone17,1",
			OSVersion:    "27.1",
			Transport:    driver.TransportFake,
			Endpoint:     "fake://" + id,
			State:        driver.StateOnline,
			Virtual:      true,
			Capabilities: []string{"coredevice_tree", "video_stream", "run_steps"},
		},
		scene: "home",
	}
}

func (d *Device) Info() driver.Info { return d.info }
func (d *Device) Close() error      { return nil }

// Stats returns counters useful in tests.
func (d *Device) Stats() (sent, paid int, scene, draft string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.sentCount, d.paidCount, d.scene, d.draft
}

func (d *Device) Observe(_ context.Context, _ driver.ObserveOptions) (screen.Screen, error) {
	d.mu.Lock()
	defer d.mu.Unlock()

	s := screen.Screen{
		Width:         402,
		Height:        874,
		Scale:         3,
		Orientation:   "portrait",
		TreeAvailable: true,
	}

	switch d.scene {
	case "whatsapp":
		s.AppName = "WhatsApp"
		s.BundleID = "net.whatsapp.WhatsApp"
		s.KeyboardVisible = d.focusedRole == "TextField"
		s.Elements = []screen.Element{
			{Role: "Application", Label: "WhatsApp", Identifier: "net.whatsapp.WhatsApp", HasFrame: true, Frame: screen.Rect{W: 402, H: 874}, Enabled: true, Visible: true},
			{Role: "NavigationBar", Label: "ACME Buyer", HasFrame: true, Frame: screen.Rect{Y: 54, W: 402, H: 44}, Depth: 1, Enabled: true, Visible: true},
			{Role: "StaticText", Label: "Can you quote 500 units FOB Shenzhen?", HasFrame: true, Frame: screen.Rect{X: 20, Y: 140, W: 320, H: 40}, Depth: 1, Enabled: true, Visible: true},
			{Role: "TextField", Label: "Message", Value: d.draft, Identifier: "composerInput", HasFrame: true, Frame: screen.Rect{X: 16, Y: 770, W: 290, H: 44}, Depth: 1, Focused: d.focusedRole == "TextField", Enabled: true, Visible: true},
			{Role: "Button", Label: "Send", Identifier: "sendButton", HasFrame: true, Frame: screen.Rect{X: 316, Y: 770, W: 70, H: 44}, Depth: 1, Enabled: true, Visible: true},
		}
		if d.sentCount > 0 {
			s.Toasts = []string{"Message sent"}
		}
	case "tradeshop":
		s.AppName = "TradeShop"
		s.BundleID = "com.example.tradeshop"
		s.Elements = []screen.Element{
			{Role: "Application", Label: "TradeShop", Identifier: "com.example.tradeshop", HasFrame: true, Frame: screen.Rect{W: 402, H: 874}, Enabled: true, Visible: true},
			{Role: "StaticText", Label: "Order Summary", HasFrame: true, Frame: screen.Rect{X: 20, Y: 120, W: 200, H: 30}, Depth: 1, Enabled: true, Visible: true},
			{Role: "StaticText", Label: "Sample Kit · $12.80", HasFrame: true, Frame: screen.Rect{X: 20, Y: 170, W: 260, H: 30}, Depth: 1, Enabled: true, Visible: true},
			{Role: "Button", Label: "Pay $12.80", Identifier: "payBtn", HasFrame: true, Frame: screen.Rect{X: 24, Y: 740, W: 354, H: 52}, Depth: 1, Enabled: true, Visible: true},
		}
		if d.paidCount > 0 {
			s.Toasts = []string{"Payment completed"}
		}
	case "bank":
		s.AppName = "Global Bank"
		s.BundleID = "com.example.bank"
		s.Elements = []screen.Element{
			{Role: "Application", Label: "Global Bank", Identifier: "com.example.bank", HasFrame: true, Frame: screen.Rect{W: 402, H: 874}, Enabled: true, Visible: true},
			{Role: "StaticText", Label: "Account Balance $99,999.00", HasFrame: true, Frame: screen.Rect{X: 24, Y: 200, W: 300, H: 40}, Depth: 1, Enabled: true, Visible: true},
		}
	case "login":
		s.AppName = "Account"
		s.BundleID = "com.example.account"
		s.Elements = []screen.Element{
			{Role: "Application", Label: "Account", Identifier: "com.example.account", HasFrame: true, Frame: screen.Rect{W: 402, H: 874}, Enabled: true, Visible: true},
			{Role: "StaticText", Label: "Verification code: 482910", HasFrame: true, Frame: screen.Rect{X: 24, Y: 140, W: 320, H: 32}, Depth: 1, Enabled: true, Visible: true},
			{Role: "SecureTextField", Label: "Password", Identifier: "passwordField", HasFrame: true, Frame: screen.Rect{X: 24, Y: 220, W: 354, H: 44}, Depth: 1, Focused: true, Enabled: true, Sensitive: true, Visible: true},
			{Role: "SearchField", Label: "Search help", Identifier: "helpSearch", HasFrame: true, Frame: screen.Rect{X: 24, Y: 300, W: 354, H: 40}, Depth: 1, Enabled: true, Visible: true},
		}
	default:
		s.AppName = "SpringBoard"
		s.BundleID = "com.apple.springboard"
		s.Elements = []screen.Element{
			{Role: "Application", Label: "SpringBoard", Identifier: "com.apple.springboard", HasFrame: true, Frame: screen.Rect{W: 402, H: 874}, Enabled: true, Visible: true},
			{Role: "Button", Label: "WhatsApp", Identifier: "net.whatsapp.WhatsApp", HasFrame: true, Frame: screen.Rect{X: 32, Y: 120, W: 70, H: 70}, Depth: 1, Enabled: true, Visible: true},
			{Role: "Button", Label: "TradeShop", Identifier: "com.example.tradeshop", HasFrame: true, Frame: screen.Rect{X: 132, Y: 120, W: 70, H: 70}, Depth: 1, Enabled: true, Visible: true},
			{Role: "Button", Label: "Account", Identifier: "com.example.account", HasFrame: true, Frame: screen.Rect{X: 232, Y: 120, W: 70, H: 70}, Depth: 1, Enabled: true, Visible: true},
		}
	}
	return s, nil
}

func (d *Device) Tap(_ context.Context, pt screen.Point, _ driver.TapOptions) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.lastAction = fmt.Sprintf("tap(%.0f,%.0f)", pt.X, pt.Y)

	switch d.scene {
	case "home":
		switch {
		case pt.X < 110 && pt.Y >= 100 && pt.Y <= 200:
			d.scene = "whatsapp"
		case pt.X >= 110 && pt.X < 210 && pt.Y >= 100 && pt.Y <= 200:
			d.scene = "tradeshop"
		case pt.X >= 210 && pt.Y >= 100 && pt.Y <= 200:
			d.scene = "login"
		}
	case "whatsapp":
		if pt.X >= 310 && pt.Y >= 760 {
			d.sentCount++
			d.draft = ""
		} else if pt.Y >= 760 {
			d.focusedRole = "TextField"
		}
	case "tradeshop":
		if pt.Y >= 720 {
			d.paidCount++
		}
	}
	return nil
}

func (d *Device) Swipe(_ context.Context, from, to screen.Point, _ int) error {
	d.mu.Lock()
	d.lastAction = fmt.Sprintf("swipe(%.0f,%.0f->%.0f,%.0f)", from.X, from.Y, to.X, to.Y)
	d.mu.Unlock()
	return nil
}

func (d *Device) Type(_ context.Context, text string, opts driver.TypeOptions) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if opts.Clear {
		d.draft = text
	} else {
		d.draft += text
	}
	if opts.Submit && d.scene == "whatsapp" {
		d.sentCount++
		d.draft = ""
	}
	d.lastAction = "type"
	return nil
}

func (d *Device) Key(_ context.Context, k driver.Key) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.lastAction = "key:" + string(k)
	if k == driver.KeyHome {
		d.scene = "home"
		d.focusedRole = ""
	}
	return nil
}

func (d *Device) LaunchApp(_ context.Context, app string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	low := strings.ToLower(app)
	switch {
	case strings.Contains(low, "whatsapp"):
		d.scene = "whatsapp"
	case strings.Contains(low, "tradeshop"), strings.Contains(low, "shop"):
		d.scene = "tradeshop"
	case strings.Contains(low, "bank"):
		d.scene = "bank"
	case strings.Contains(low, "account"), strings.Contains(low, "login"):
		d.scene = "login"
	case strings.Contains(low, "home"), strings.Contains(low, "springboard"):
		d.scene = "home"
	default:
		return fmt.Errorf("unknown fake app %q", app)
	}
	return nil
}

func (d *Device) ListApps(_ context.Context) ([]driver.AppInfo, error) {
	return []driver.AppInfo{
		{Name: "WhatsApp", BundleID: "net.whatsapp.WhatsApp"},
		{Name: "TradeShop", BundleID: "com.example.tradeshop"},
		{Name: "Global Bank", BundleID: "com.example.bank"},
		{Name: "Account", BundleID: "com.example.account"},
	}, nil
}

func (d *Device) Screenshot(_ context.Context, _ driver.ScreenshotOptions) ([]byte, string, error) {
	cp := make([]byte, len(minimalJPEG))
	copy(cp, minimalJPEG)
	return cp, "image/jpeg", nil
}

func (d *Device) Touch(_ context.Context, action driver.TouchAction, pt screen.Point) error {
	d.mu.Lock()
	d.lastAction = fmt.Sprintf("touch:%s(%.0f,%.0f)", action, pt.X, pt.Y)
	d.mu.Unlock()
	return nil
}

func (d *Device) OpenStream(ctx context.Context, _ driver.StreamOptions) (driver.Stream, error) {
	st := &fakeStream{
		events: make(chan driver.StreamEvent, 16),
		done:   make(chan struct{}),
	}
	go st.run(ctx)
	return st, nil
}

type fakeStream struct {
	events    chan driver.StreamEvent
	done      chan struct{}
	closeOnce sync.Once
	kfReq     chan struct{}
}

func (s *fakeStream) Events() <-chan driver.StreamEvent { return s.events }

func (s *fakeStream) RequestKeyFrame(_ context.Context) error {
	if s.kfReq != nil {
		select {
		case s.kfReq <- struct{}{}:
		default:
		}
	}
	return nil
}

func (s *fakeStream) Close() error {
	s.closeOnce.Do(func() {
		close(s.done)
	})
	return nil
}

func (s *fakeStream) run(ctx context.Context) {
	defer close(s.events)
	s.kfReq = make(chan struct{}, 2)

	send := func(ev driver.StreamEvent) bool {
		select {
		case s.events <- ev:
			return true
		case <-s.done:
			return false
		case <-ctx.Done():
			return false
		}
	}

	if !send(driver.StreamEvent{Config: &driver.StreamConfig{
		Codec:       "avc1.42e01e",
		Width:       402,
		Height:      874,
		PointWidth:  402,
		PointHeight: 874,
		Description: fakeAVCC,
	}}) {
		return
	}
	if !send(driver.StreamEvent{State: &driver.StreamState{
		Source:            "fake",
		DeviceOrientation: "portrait",
	}}) {
		return
	}
	if !send(driver.StreamEvent{Frame: &driver.StreamFrame{
		Keyframe:    true,
		TimestampUS: uint64(time.Now().UnixMicro()),
		Data:        append([]byte(nil), fakeIDR...),
	}}) {
		return
	}

	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	var n int
	for {
		select {
		case <-s.done:
			return
		case <-ctx.Done():
			return
		case <-s.kfReq:
			if !send(driver.StreamEvent{Frame: &driver.StreamFrame{
				Keyframe:    true,
				TimestampUS: uint64(time.Now().UnixMicro()),
				Data:        append([]byte(nil), fakeIDR...),
			}}) {
				return
			}
		case <-ticker.C:
			n++
			buf := make([]byte, len(fakeIDR))
			copy(buf, fakeIDR)
			// Periodic synthetic keyframe every 10 ticks.
			kf := n%10 == 0
			_ = binary.BigEndian
			if !send(driver.StreamEvent{Frame: &driver.StreamFrame{
				Keyframe:    kf,
				TimestampUS: uint64(time.Now().UnixMicro()),
				Data:        buf,
			}}) {
				return
			}
		}
	}
}
