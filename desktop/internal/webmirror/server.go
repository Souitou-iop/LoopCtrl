// Package webmirror provides a lightweight, loopback-only WebCodecs mirror and
// manual takeover page backed by the gateway's single-stream hub. It is designed
// to embed cleanly into CY-Horizon (Electron) without DOM injection and to serve
// tailnet viewing without exposing agent tokens or approvals.
package webmirror

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	_ "embed"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

//go:embed page.html
var pageHTML string

// DefaultAddr is the default loopback address for WebMirror.
const DefaultAddr = "127.0.0.1:17466"

// Source provides devices, video stream fan-out, and manual takeover input.
type Source interface {
	Devices() []gateway.DeviceView
	Stream(ctx context.Context, deviceID string, opt driver.StreamOptions) (driver.Stream, error)
	OpenAudio(ctx context.Context, deviceID string) (driver.AudioStream, error)
	Touch(deviceID string, a driver.TouchAction, p screen.Point) error
	Key(deviceID string, k driver.Key) error
}

// Options configure a WebMirror server.
type Options struct {
	Source       Source
	AllowControl bool
	AllowEmbed   bool     // Permits Electron/webview embedding without strict same-origin WS rejection
	OwnNames     []string // Extra allowed Host names (e.g. Tailnet DNS names)
}

// Server serves the WebMirror page and /ws WebSocket endpoint.
type Server struct {
	src          Source
	allowControl bool
	allowEmbed   bool
	ownNames     map[string]bool

	mu           sync.Mutex
	viewToken    string
	controlToken string
	conns        map[*websocket.Conn]struct{}
}

// New constructs a WebMirror server with fresh in-memory-only tokens.
func New(opts Options) *Server {
	own := map[string]bool{}
	for _, n := range opts.OwnNames {
		if n = strings.ToLower(strings.TrimSpace(n)); n != "" {
			own[n] = true
		}
	}
	s := &Server{
		src:          opts.Source,
		allowControl: opts.AllowControl,
		allowEmbed:   opts.AllowEmbed,
		ownNames:     own,
		viewToken:    newHexToken(16),
		conns:        make(map[*websocket.Conn]struct{}),
	}
	if opts.AllowControl {
		s.controlToken = newHexToken(16)
	}
	return s
}

// ViewToken returns the read-only watch token (in-memory only).
func (s *Server) ViewToken() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.viewToken
}

// ControlToken returns the interactive control token (empty when disabled).
func (s *Server) ControlToken() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.controlToken
}

// Handler returns an http.Handler serving / and /ws.
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/", s.servePage)
	mux.HandleFunc("/ws", s.serveWS)
	mux.HandleFunc("/audio-ws", s.serveAudioWS)
	return mux
}

func (s *Server) serveAudioWS(w http.ResponseWriter, r *http.Request) {
	if !s.checkRequest(w, r) {
		return
	}
	acceptOpts := &websocket.AcceptOptions{}
	if s.allowEmbed {
		acceptOpts.InsecureSkipVerify = true
	}
	conn, err := websocket.Accept(w, r, acceptOpts)
	if err != nil {
		return
	}
	defer conn.CloseNow()
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	_, raw, err := conn.Read(ctx)
	if err != nil {
		return
	}
	var hello struct{ Type, Token, Device string }
	if json.Unmarshal(raw, &hello) != nil || hello.Type != "hello" {
		_ = conn.Close(websocket.StatusPolicyViolation, "expected hello")
		return
	}
	canControl, ok := s.authenticate(hello.Token)
	if !ok {
		_ = conn.Close(websocket.StatusPolicyViolation, "invalid mirror token")
		return
	}
	if hello.Device == "" {
		devs := s.src.Devices()
		if len(devs) > 0 {
			hello.Device = devs[0].Info.ID
		}
	}
	stream, err := s.src.OpenAudio(ctx, hello.Device)
	if err != nil {
		_ = conn.Close(websocket.StatusUnsupportedData, err.Error())
		return
	}
	defer stream.Close()
	ready, _ := json.Marshal(map[string]any{"type": "audio-ready", "device": hello.Device, "canControl": canControl, "sample_rate": 48000, "channels": 2, "bits": 16})
	if err := conn.Write(ctx, websocket.MessageText, ready); err != nil {
		return
	}
	for {
		select {
		case <-ctx.Done():
			return
		case pkt, ok := <-stream.Packets():
			if !ok {
				return
			}
			if len(pkt.PCM) == 0 {
				continue
			}
			if err := conn.Write(ctx, websocket.MessageBinary, pkt.PCM); err != nil {
				return
			}
		}
	}
}

func (s *Server) checkRequest(w http.ResponseWriter, r *http.Request) bool {
	if r.Header.Get("Tailscale-Funnel-Request") != "" {
		http.Error(w, "public funnel refused", http.StatusForbidden)
		return false
	}
	if !s.hostAllowed(r.Host) {
		http.Error(w, "forbidden host", http.StatusForbidden)
		return false
	}
	return true
}

func (s *Server) hostAllowed(rawHost string) bool {
	if rawHost == "" {
		return false
	}
	host := rawHost
	if hPart, _, err := net.SplitHostPort(rawHost); err == nil {
		host = hPart
	}
	host = strings.ToLower(strings.Trim(host, "[]"))
	if host == "localhost" || s.ownNames[host] {
		return true
	}
	addr, err := netip.ParseAddr(host)
	return err == nil && addr.IsLoopback()
}

func (s *Server) servePage(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	if !s.checkRequest(w, r) {
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Security-Policy", "default-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self' ws: wss:")
	_, _ = w.Write([]byte(pageHTML))
}

func (s *Server) serveWS(w http.ResponseWriter, r *http.Request) {
	if !s.checkRequest(w, r) {
		return
	}
	acceptOpts := &websocket.AcceptOptions{}
	if s.allowEmbed {
		acceptOpts.InsecureSkipVerify = true
	}
	conn, err := websocket.Accept(w, r, acceptOpts)
	if err != nil {
		return
	}
	s.mu.Lock()
	if len(s.conns) >= 16 {
		s.mu.Unlock()
		_ = conn.Close(websocket.StatusPolicyViolation, "too many mirror connections")
		return
	}
	s.conns[conn] = struct{}{}
	s.mu.Unlock()

	defer func() {
		s.mu.Lock()
		delete(s.conns, conn)
		s.mu.Unlock()
		_ = conn.CloseNow()
	}()

	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()

	// First WebSocket message must be hello with token.
	helloCtx, helloCancel := context.WithTimeout(ctx, 10*time.Second)
	_, rawHello, err := conn.Read(helloCtx)
	helloCancel()
	if err != nil {
		return
	}
	var hello struct {
		Type   string `json:"type"`
		Token  string `json:"token"`
		Device string `json:"device"`
	}
	if err := json.Unmarshal(rawHello, &hello); err != nil || hello.Type != "hello" {
		_ = conn.Close(websocket.StatusPolicyViolation, "expected hello")
		return
	}

	canControl, ok := s.authenticate(hello.Token)
	if !ok {
		_ = conn.Close(websocket.StatusPolicyViolation, "invalid mirror token")
		return
	}

	devices := s.src.Devices()
	deviceID := hello.Device
	if deviceID == "" && len(devices) > 0 {
		deviceID = devices[0].Info.ID
	}

	// Send initial metadata & capabilities.
	initMsg, _ := json.Marshal(map[string]any{
		"type":       "ready",
		"device":     deviceID,
		"canControl": canControl,
		"devices":    devices,
	})
	if err := conn.Write(ctx, websocket.MessageText, initMsg); err != nil {
		return
	}

	if deviceID == "" {
		return
	}

	stream, err := s.src.Stream(ctx, deviceID, driver.StreamOptions{Quality: "medium", Codec: "h264"})
	if err != nil {
		errMsg, _ := json.Marshal(map[string]any{"type": "error", "message": err.Error()})
		_ = conn.Write(ctx, websocket.MessageText, errMsg)
		return
	}
	defer stream.Close()

	// Writer goroutine pushes stream config/state/frames down the WebSocket.
	var writeMu sync.Mutex
	writeText := func(v any) error {
		b, _ := json.Marshal(v)
		writeMu.Lock()
		defer writeMu.Unlock()
		return conn.Write(ctx, websocket.MessageText, b)
	}
	writeBinary := func(b []byte) error {
		writeMu.Lock()
		defer writeMu.Unlock()
		return conn.Write(ctx, websocket.MessageBinary, b)
	}

	var ptW, ptH float64 = 402, 874
	var ptMu sync.Mutex

	go func() {
		defer cancel()
		for ev := range stream.Events() {
			if ev.Err != nil {
				return
			}
			if ev.Config != nil {
				ptMu.Lock()
				if ev.Config.PointWidth > 0 {
					ptW = ev.Config.PointWidth
				}
				if ev.Config.PointHeight > 0 {
					ptH = ev.Config.PointHeight
				}
				ptMu.Unlock()
				if err := writeText(map[string]any{
					"type":         "config",
					"codec":        ev.Config.Codec,
					"width":        ev.Config.Width,
					"height":       ev.Config.Height,
					"point_width":  ev.Config.PointWidth,
					"point_height": ev.Config.PointHeight,
					"crop_width":   ev.Config.CropWidth,
					"crop_height":  ev.Config.CropHeight,
					"description":  base64.StdEncoding.EncodeToString(ev.Config.Description),
				}); err != nil {
					return
				}
			}
			if ev.State != nil {
				if err := writeText(map[string]any{
					"type":   "state",
					"paused": ev.State.Paused,
					"hidden": ev.State.Hidden,
				}); err != nil {
					return
				}
			}
			if ev.Frame != nil {
				pkt := make([]byte, 9+len(ev.Frame.Data))
				if ev.Frame.Keyframe {
					pkt[0] = 1
				}
				binary.BigEndian.PutUint64(pkt[1:9], ev.Frame.TimestampUS)
				copy(pkt[9:], ev.Frame.Data)
				if err := writeBinary(pkt); err != nil {
					return
				}
			}
		}
	}()

	// Reader loop handles keyframe requests, pings, and control inputs.
	for {
		_, msg, err := conn.Read(ctx)
		if err != nil {
			if !errors.Is(err, context.Canceled) {
				return
			}
			return
		}
		var in struct {
			Type string  `json:"type"`
			A    string  `json:"a"`
			X    float64 `json:"x"`
			Y    float64 `json:"y"`
			Key  string  `json:"key"`
			Text string  `json:"text"`
		}
		if json.Unmarshal(msg, &in) != nil {
			continue
		}
		switch in.Type {
		case "ping":
			_ = writeText(map[string]any{"type": "pong"})
		case "keyframe":
			_ = stream.RequestKeyFrame(ctx)
		case "touch":
			if !canControl {
				_ = conn.Close(websocket.StatusPolicyViolation, "watch-only link cannot control phone")
				return
			}
			ptMu.Lock()
			w, h := ptW, ptH
			ptMu.Unlock()
			pt := screen.Point{
				X: clamp01(in.X) * w,
				Y: clamp01(in.Y) * h,
			}
			var act driver.TouchAction
			switch in.A {
			case "down":
				act = driver.TouchDown
			case "move":
				act = driver.TouchMove
			case "up":
				act = driver.TouchUp
			case "cancel":
				act = driver.TouchCancel
			default:
				continue
			}
			_ = s.src.Touch(deviceID, act, pt)
		case "key":
			if !canControl {
				_ = conn.Close(websocket.StatusPolicyViolation, "watch-only link cannot control phone")
				return
			}
			// every key the driver knows; anything else is ignored
			switch k := driver.Key(in.Key); k {
			case driver.KeyHome, driver.KeyBack, driver.KeyEnter, driver.KeyTab, driver.KeyDelete, driver.KeyEscape,
				driver.KeyVolumeUp, driver.KeyVolumeDown, driver.KeyPower:
				_ = s.src.Key(deviceID, k)
			}
		case "text":
			if !canControl {
				_ = conn.Close(websocket.StatusPolicyViolation, "watch-only link cannot control phone")
				return
			}
			// typing goes through the source when it can type (the gateway does); capped like a paste
			if t, ok := s.src.(interface{ Text(string, string) error }); ok && in.Text != "" && len(in.Text) <= 4096 {
				_ = t.Text(deviceID, in.Text)
			}
		}
	}
}

func (s *Server) authenticate(tok string) (canControl, ok bool) {
	s.mu.Lock()
	vt := s.viewToken
	ct := s.controlToken
	s.mu.Unlock()
	if ct != "" && subtle.ConstantTimeCompare([]byte(tok), []byte(ct)) == 1 {
		return true, true
	}
	if vt != "" && subtle.ConstantTimeCompare([]byte(tok), []byte(vt)) == 1 {
		return false, true
	}
	return false, false
}

func clamp01(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 1 {
		return 1
	}
	return v
}

func newHexToken(nBytes int) string {
	b := make([]byte, nBytes)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}
