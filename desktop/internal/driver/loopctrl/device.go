package loopctrl

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/audio"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

// Device implements driver.Device and driver.BatchRunner on top of a LoopCtrl Client.
type Device struct {
	info   driver.Info
	client *Client

	mu        sync.Mutex
	touching  bool
	audioMode driver.AudioMode
}

// NewDevice wraps a paired LoopCtrl Client as a driver.Device.
func NewDevice(info driver.Info, client *Client) *Device {
	return &Device{
		info:      info,
		client:    client,
		audioMode: driver.AudioOff,
	}
}

// Client returns the underlying protocol client.
func (d *Device) Client() *Client { return d.client }

// Info returns the device's static metadata.
func (d *Device) Info() driver.Info { return d.info }

// Close releases local device resources.
func (d *Device) Close() error { return nil }

type deviceInfoResp struct {
	DeviceName        string   `json:"device_name"`
	Model             string   `json:"model"`
	Orientation       string   `json:"orientation"`
	DeviceOrientation string   `json:"device_orientation"`
	SystemVersion     string   `json:"system_version"`
	PointWidth        float64  `json:"point_width"`
	PointHeight       float64  `json:"point_height"`
	Scale             float64  `json:"scale"`
	Capabilities      []string `json:"capabilities"`
	System            struct {
		ScreenLocked  bool   `json:"screen_locked"`
		ForegroundApp string `json:"foreground_app"`
	} `json:"system"`
	Core struct {
		TreeAvailable *bool `json:"tree_available"`
	} `json:"core"`
}

func (d *Device) Observe(ctx context.Context, opts driver.ObserveOptions) (screen.Screen, error) {
	rawInfo, err := d.client.Call(ctx, "device_info", nil)
	if err != nil {
		return screen.Screen{}, err
	}
	var di deviceInfoResp
	if err := json.Unmarshal(rawInfo, &di); err != nil {
		return screen.Screen{}, err
	}

	scr := screen.Screen{
		Width:         di.PointWidth,
		Height:        di.PointHeight,
		Scale:         di.Scale,
		Orientation:   di.Orientation,
		Locked:        di.System.ScreenLocked,
		BundleID:      di.System.ForegroundApp,
		TreeAvailable: true,
	}
	if scr.Locked {
		return scr, nil
	}

	if di.Core.TreeAvailable != nil {
		scr.TreeAvailable = *di.Core.TreeAvailable
	}

	psParams := map[string]any{
		"visible_only": true,
		"max_children": 50,
	}
	if opts.BundleID != "" {
		psParams["bundle_id"] = opts.BundleID
	}

	if scr.TreeAvailable {
		rawTree, err := d.client.Call(ctx, "page_source", psParams)
		if err == nil {
			var ps struct {
				Source    string `json:"source"`
				Truncated bool   `json:"truncated"`
				Settling  bool   `json:"settling"`
			}
			if json.Unmarshal(rawTree, &ps) == nil {
				scr.Elements = screen.ParseLoopCtrlPageSource(ps.Source)
				scr.Truncated = ps.Truncated
				scr.Settling = ps.Settling
				for _, el := range scr.Elements {
					if el.Role == "Application" && el.Label != "" {
						scr.AppName = el.Label
						if scr.BundleID == "" && el.Identifier != "" {
							scr.BundleID = el.Identifier
						}
						break
					}
				}
			}
		} else {
			scr.TreeAvailable = false
		}
	}

	// Fallback / supplement with device-side Vision OCR when tree is unavailable or sparse.
	if opts.IncludeOCR || !scr.TreeAvailable || len(scr.Elements) <= 2 {
		rawOCR, ocrErr := d.client.Call(ctx, "screen_text", map[string]any{"match": "fast"})
		if ocrErr == nil {
			var ocrResp struct {
				Items []struct {
					Label      string  `json:"label"`
					Confidence float64 `json:"confidence"`
					X          float64 `json:"x"`
					Y          float64 `json:"y"`
					Width      float64 `json:"width"`
					Height     float64 `json:"height"`
				} `json:"items"`
			}
			if json.Unmarshal(rawOCR, &ocrResp) == nil {
				for _, item := range ocrResp.Items {
					scr.OCR = append(scr.OCR, screen.OCRItem{
						Text:       item.Label,
						Confidence: item.Confidence,
						Frame:      screen.Rect{X: item.X, Y: item.Y, W: item.Width, H: item.Height},
					})
				}
			}
		}
	}
	return scr, nil
}

func (d *Device) Tap(ctx context.Context, pt screen.Point, opts driver.TapOptions) error {
	method := "tap"
	params := map[string]any{
		"x": pt.X,
		"y": pt.Y,
	}
	switch {
	case opts.DoubleTap:
		method = "double_tap"
	case opts.LongPress:
		method = "long_press"
		if opts.DurationMS > 0 {
			params["duration"] = float64(opts.DurationMS) / 1000.0
		}
	}
	_, err := d.client.Call(ctx, method, params)
	return err
}

func (d *Device) Swipe(ctx context.Context, from, to screen.Point, durationMS int) error {
	params := map[string]any{
		"from_x": from.X,
		"from_y": from.Y,
		"to_x":   to.X,
		"to_y":   to.Y,
	}
	if durationMS > 0 {
		params["duration"] = float64(durationMS) / 1000.0
	}
	_, err := d.client.Call(ctx, "drag", params)
	return err
}

func (d *Device) Type(ctx context.Context, text string, opts driver.TypeOptions) error {
	params := map[string]any{
		"text":   text,
		"clear":  opts.Clear,
		"submit": opts.Submit,
	}
	_, err := d.client.Call(ctx, "type", params)
	return err
}

func (d *Device) Key(ctx context.Context, k driver.Key) error {
	switch k {
	case driver.KeyHome:
		_, err := d.client.Call(ctx, "home", nil)
		return err
	case driver.KeyBack:
		// iOS has no hardware Back button; synthesize standard left-edge swipe back.
		_, err := d.client.Call(ctx, "swipe", map[string]any{
			"x":         2,
			"y":         420,
			"direction": "right",
			"distance":  260,
		})
		return err
	case driver.KeyVolumeUp, driver.KeyVolumeDown, driver.KeyPower:
		_, err := d.client.Call(ctx, "button", map[string]any{
			"button": string(k),
			"phase":  "press",
		})
		return err
	default:
		_, err := d.client.Call(ctx, "key", map[string]any{"key": string(k)})
		return err
	}
}

func (d *Device) LaunchApp(ctx context.Context, app string) error {
	params := map[string]any{}
	if strings.Contains(app, ".") && !strings.Contains(app, " ") {
		params["bundle_id"] = app
	} else {
		params["name"] = app
	}
	_, err := d.client.Call(ctx, "launch_app", params)
	return err
}

func (d *Device) ListApps(ctx context.Context) ([]driver.AppInfo, error) {
	raw, err := d.client.Call(ctx, "list_apps", nil)
	if err != nil {
		return nil, err
	}
	var resp struct {
		Apps []struct {
			Name     string `json:"name"`
			BundleID string `json:"bundle_id"`
		} `json:"apps"`
		Items []struct {
			Name     string `json:"name"`
			BundleID string `json:"bundle_id"`
		} `json:"items"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil, err
	}
	out := make([]driver.AppInfo, 0, len(resp.Apps)+len(resp.Items))
	for _, a := range resp.Apps {
		out = append(out, driver.AppInfo{Name: a.Name, BundleID: a.BundleID})
	}
	for _, a := range resp.Items {
		out = append(out, driver.AppInfo{Name: a.Name, BundleID: a.BundleID})
	}
	return out, nil
}

func (d *Device) Screenshot(ctx context.Context, opts driver.ScreenshotOptions) ([]byte, string, error) {
	format := opts.Format
	if format == "" {
		format = "jpeg"
	}
	params := map[string]any{"format": format}
	if opts.Scale > 0 {
		params["scale"] = opts.Scale
	}
	if opts.Quality > 0 {
		params["quality"] = opts.Quality
	}
	raw, err := d.client.Call(ctx, "screenshot", params)
	if err != nil {
		return nil, "", err
	}
	var resp struct {
		Format string `json:"format"`
		Data   string `json:"data"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil, "", err
	}
	data, err := base64.StdEncoding.DecodeString(resp.Data)
	if err != nil {
		return nil, "", fmt.Errorf("decode screenshot base64: %w", err)
	}
	mime := "image/jpeg"
	if strings.EqualFold(resp.Format, "png") {
		mime = "image/png"
	}
	return data, mime, nil
}

func (d *Device) Touch(ctx context.Context, action driver.TouchAction, pt screen.Point) error {
	var phase string
	switch action {
	case driver.TouchDown:
		phase = "begin"
	case driver.TouchMove:
		phase = "move"
	case driver.TouchUp:
		phase = "end"
	case driver.TouchCancel:
		phase = "cancel"
	default:
		return fmt.Errorf("unknown touch action %q", action)
	}
	d.mu.Lock()
	if action == driver.TouchDown {
		d.touching = true
	} else if action == driver.TouchUp || action == driver.TouchCancel {
		d.touching = false
	}
	d.mu.Unlock()

	params := map[string]any{
		"phase":  phase,
		"manual": true,
		"space":  "interface",
	}
	if action != driver.TouchCancel {
		params["x"] = pt.X
		params["y"] = pt.Y
	}
	_, err := d.client.Call(ctx, "touch", params)
	return err
}

func (d *Device) OpenStream(ctx context.Context, opts driver.StreamOptions) (driver.Stream, error) {
	return d.client.OpenStream(ctx, opts)
}

func (d *Device) AudioMode() driver.AudioMode {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.audioMode
}

func (d *Device) SetAudioMode(ctx context.Context, mode driver.AudioMode) error {
	switch mode {
	case driver.AudioOff, driver.AudioMirror, driver.AudioPhoneMuted, driver.AudioBoth, driver.AudioComputer:
	default:
		return fmt.Errorf("invalid audio mode %q", mode)
	}
	muted := mode == driver.AudioPhoneMuted || mode == driver.AudioComputer
	if _, err := d.client.Call(ctx, "phone_muted", map[string]any{"muted": muted}); err != nil {
		return err
	}
	d.mu.Lock()
	d.audioMode = mode
	d.mu.Unlock()
	return nil
}

func (d *Device) AudioStream(ctx context.Context) (driver.AudioStream, error) {
	stream, err := d.client.OpenStream(ctx, driver.StreamOptions{Quality: "low", Codec: "h264", Encrypt: true})
	if err != nil {
		return nil, err
	}
	return newAudioStream(ctx, stream), nil
}

type audioStream struct {
	packets chan driver.AudioPacket
	err     chan error
	close   func() error
	once    sync.Once
}

func newAudioStream(ctx context.Context, stream driver.Stream) *audioStream {
	ctx, cancel := context.WithCancel(ctx)
	as := &audioStream{packets: make(chan driver.AudioPacket, 16), err: make(chan error, 1), close: func() error {
		cancel()
		return stream.Close()
	}}
	go func() {
		defer close(as.packets)
		defer close(as.err)
		decoder := audio.NewDecoder()
		for {
			select {
			case <-ctx.Done():
				return
			case ev, ok := <-stream.Events():
				if !ok {
					if err := streamErr(stream); err != nil {
						as.err <- err
					}
					return
				}
				if ev.Err != nil {
					as.err <- ev.Err
					return
				}
				if ev.Audio == nil {
					continue
				}
				pcm, err := decoder.Decode(ctx, ev.Audio.Data, ev.Audio.PCM)
				if err != nil {
					as.err <- err
					return
				}
				select {
				case as.packets <- driver.AudioPacket{PCM: pcm, PTS: time.Duration(ev.Audio.TimestampUS) * time.Microsecond}:
				case <-ctx.Done():
					return
				}
			}
		}
	}()
	return as
}

func streamErr(stream driver.Stream) error {
	if x, ok := stream.(interface{ Err() error }); ok {
		return x.Err()
	}
	return nil
}

func (s *audioStream) SampleRate() int                    { return audio.SampleRate }
func (s *audioStream) Channels() int                      { return audio.Channels }
func (s *audioStream) Packets() <-chan driver.AudioPacket { return s.packets }
func (s *audioStream) Err() error {
	select {
	case err := <-s.err:
		return err
	default:
		return nil
	}
}
func (s *audioStream) Close() error {
	var err error
	s.once.Do(func() { err = s.close() })
	return err
}

func (d *Device) RunBatch(ctx context.Context, steps []driver.BatchStep) (driver.BatchResult, error) {
	if len(steps) == 0 {
		return driver.BatchResult{}, errors.New("steps cannot be empty")
	}
	raw, err := d.client.Call(ctx, "run_steps", map[string]any{
		"steps":   steps,
		"observe": "compact",
	})
	if err != nil {
		return driver.BatchResult{}, err
	}
	var resp struct {
		Completed  int    `json:"completed"`
		FailedStep *int   `json:"failed_step"`
		Hint       string `json:"hint"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return driver.BatchResult{}, err
	}
	return driver.BatchResult{
		Completed:  resp.Completed,
		FailedStep: resp.FailedStep,
		Summary:    resp.Hint,
	}, nil
}
