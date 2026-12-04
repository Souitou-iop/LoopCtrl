package loopctrl

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdh"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
)

// ClientConfig configures a LoopCtrl HTTP client for one endpoint.
type ClientConfig struct {
	BaseURL              string
	PairingKey           []byte
	ClientName           string
	TransportKind        driver.TransportKind
	RelayOrigin          string // Optional https://relay.example.com origin for Cloudflare Access
	CFAccessClientID     string
	CFAccessClientSecret string
	HTTPClient           *http.Client
}

// WhoamiInfo holds GET /whoami metadata.
type WhoamiInfo struct {
	DeviceID        string `json:"device_id"`
	Name            string `json:"name"`
	ProtocolVersion int    `json:"protocol_version"`
	ServerVersion   string `json:"server_version"`
	ControlEngine   string `json:"control_engine"`
	Via             string `json:"via"`
}

// RPCError represents a structured JSON-RPC 2.0 error returned by LoopCtrl.
type RPCError struct {
	Code    int            `json:"code"`
	Message string         `json:"message"`
	Data    map[string]any `json:"data,omitempty"`
}

func (e *RPCError) Error() string {
	if code, ok := e.Data["code"].(string); ok && code != "" {
		return fmt.Sprintf("rpc error %d (%s): %s", e.Code, code, e.Message)
	}
	return fmt.Sprintf("rpc error %d: %s", e.Code, e.Message)
}

// IsPausedByOwner reports whether the phone's owner paused remote control (-32003).
func (e *RPCError) IsPausedByOwner() bool {
	if e.Code == -32003 {
		return true
	}
	code, _ := e.Data["code"].(string)
	return code == "paused_by_owner"
}

// PairError represents an HTTP error returned by POST /pair.
type PairError struct {
	Status     int
	Code       string
	Message    string
	RetryAfter int
}

func (e *PairError) Error() string {
	return fmt.Sprintf("pair error %d (%s): %s", e.Status, e.Code, e.Message)
}

// Client talks to one LoopCtrl HTTP endpoint (/whoami, /pair, /rpc, /stream).
type Client struct {
	baseURL              string
	transportKind        driver.TransportKind
	clientName           string
	relayOrigin          string
	cfAccessClientID     string
	cfAccessClientSecret string
	http                 *http.Client
	streamHTTP           *http.Client

	mu         sync.RWMutex
	pairingKey []byte
	tokID      string
	rpcSeq     atomic.Int64
}

// NewClient constructs a Client for cfg.BaseURL.
func NewClient(cfg ClientConfig) *Client {
	base := normalizeBaseURL(cfg.BaseURL)
	httpClient := cfg.HTTPClient
	if httpClient == nil {
		// Never read HTTP_PROXY/HTTPS_PROXY for LAN/USB/Tailnet connections.
		tr := &http.Transport{
			Proxy:                 nil,
			ResponseHeaderTimeout: 30 * time.Second,
		}
		httpClient = &http.Client{
			Transport: tr,
			Timeout:   45 * time.Second,
		}
	}
	streamTransport := httpClient.Transport
	streamClient := &http.Client{
		Transport: streamTransport,
		Timeout:   0, // long-lived GET /stream
	}
	name := cfg.ClientName
	if name == "" {
		name = "LoopCtrl Desktop"
	}
	c := &Client{
		baseURL:              base,
		transportKind:        cfg.TransportKind,
		clientName:           name,
		relayOrigin:          normalizeOrigin(cfg.RelayOrigin),
		cfAccessClientID:     strings.TrimSpace(cfg.CFAccessClientID),
		cfAccessClientSecret: strings.TrimSpace(cfg.CFAccessClientSecret),
		http:                 httpClient,
		streamHTTP:           streamClient,
	}
	if len(cfg.PairingKey) == 32 {
		c.SetPairingKey(cfg.PairingKey)
	}
	return c
}

func normalizeBaseURL(raw string) string {
	s := strings.TrimSpace(raw)
	if !strings.Contains(s, "://") {
		s = "http://" + s
	}
	return strings.TrimRight(s, "/")
}

func normalizeOrigin(raw string) string {
	if raw == "" {
		return ""
	}
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Scheme != "https" || u.Hostname() == "" {
		return ""
	}
	port := u.Port()
	if port == "" {
		port = "443"
	}
	return strings.ToLower(u.Hostname()) + ":" + port
}

func (c *Client) attachCloudflareHeaders(req *http.Request) {
	if c.cfAccessClientID == "" || c.cfAccessClientSecret == "" || c.relayOrigin == "" {
		return
	}
	if req.URL.Scheme != "https" {
		return
	}
	port := req.URL.Port()
	if port == "" {
		port = "443"
	}
	if strings.ToLower(req.URL.Hostname())+":"+port != c.relayOrigin {
		return
	}
	req.Header.Set("CF-Access-Client-Id", c.cfAccessClientID)
	req.Header.Set("CF-Access-Client-Secret", c.cfAccessClientSecret)
}

// BaseURL returns the normalized endpoint base URL.
func (c *Client) BaseURL() string { return c.baseURL }

// SetPairingKey sets the 32-byte pairing key used for /rpc and /stream.
func (c *Client) SetPairingKey(key []byte) {
	c.mu.Lock()
	defer c.mu.Unlock()
	cp := make([]byte, len(key))
	copy(cp, key)
	c.pairingKey = cp
	if len(cp) == 32 {
		c.tokID = TokenID(cp)
	} else {
		c.tokID = ""
	}
}

// PairingKey returns a copy of the configured pairing key and its tok id.
func (c *Client) PairingKey() ([]byte, string) {
	c.mu.RLock()
	defer c.mu.RUnlock()
	if len(c.pairingKey) != 32 {
		return nil, ""
	}
	cp := make([]byte, 32)
	copy(cp, c.pairingKey)
	return cp, c.tokID
}

// Whoami queries GET /whoami.
func (c *Client) Whoami(ctx context.Context) (WhoamiInfo, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.baseURL+"/whoami", nil)
	if err != nil {
		return WhoamiInfo{}, err
	}
	c.attachCloudflareHeaders(req)
	resp, err := c.http.Do(req)
	if err != nil {
		return WhoamiInfo{}, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return WhoamiInfo{}, err
	}
	if resp.StatusCode != http.StatusOK {
		return WhoamiInfo{}, fmt.Errorf("whoami HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	var info WhoamiInfo
	if err := json.Unmarshal(body, &info); err != nil {
		return WhoamiInfo{}, err
	}
	if info.DeviceID == "" {
		return WhoamiInfo{}, errors.New("whoami missing device_id")
	}
	return info, nil
}

// Pair performs X25519 pairing (or plain loopback pairing if priv == nil) via POST /pair.
func (c *Client) Pair(ctx context.Context, clientName string, priv *ecdh.PrivateKey) ([]byte, error) {
	if clientName == "" {
		clientName = c.clientName
	}
	payload := map[string]any{"client_name": clientName}
	if priv == nil {
		payload["plain"] = true
	} else {
		payload["pub"] = base64.StdEncoding.EncodeToString(priv.PublicKey().Bytes())
	}
	rawBody, err := json.Marshal(payload)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.baseURL+"/pair", bytes.NewReader(rawBody))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	c.attachCloudflareHeaders(req)

	// Pairing may block up to ~60s waiting for user tap.
	pairHTTP := &http.Client{Transport: c.http.Transport, Timeout: 90 * time.Second}
	resp, err := pairHTTP.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		var errWrap struct {
			Error struct {
				Code       string `json:"code"`
				Message    string `json:"message"`
				RetryAfter int    `json:"retry_after"`
			} `json:"error"`
		}
		_ = json.Unmarshal(body, &errWrap)
		return nil, &PairError{
			Status:     resp.StatusCode,
			Code:       errWrap.Error.Code,
			Message:    errWrap.Error.Message,
			RetryAfter: errWrap.Error.RetryAfter,
		}
	}

	var okResp struct {
		Tok     string `json:"tok"`
		Pub     string `json:"pub"`
		TokenCT string `json:"token_ct"`
		Token   string `json:"token"`
	}
	if err := json.Unmarshal(body, &okResp); err != nil {
		return nil, err
	}
	var key []byte
	if priv == nil {
		if okResp.Token == "" {
			return nil, errors.New("plain pair response missing token")
		}
		var decErr error
		key, decErr = decodeHex32(okResp.Token)
		if decErr != nil {
			return nil, decErr
		}
	} else {
		devPub, err := base64.StdEncoding.DecodeString(okResp.Pub)
		if err != nil || len(devPub) != 32 {
			return nil, errors.New("pair response missing valid device pub")
		}
		key, err = UnwrapPairKey(priv, devPub, okResp.TokenCT)
		if err != nil {
			return nil, err
		}
	}
	c.SetPairingKey(key)
	return key, nil
}

func decodeHex32(s string) ([]byte, error) {
	if len(s) != 64 {
		return nil, errors.New("expected 64 hex characters")
	}
	out := make([]byte, 32)
	for i := range 32 {
		hi, ok1 := unhex(s[2*i])
		lo, ok2 := unhex(s[2*i+1])
		if !ok1 || !ok2 {
			return nil, errors.New("invalid hex")
		}
		out[i] = (hi << 4) | lo
	}
	return out, nil
}

func unhex(b byte) (byte, bool) {
	switch {
	case b >= '0' && b <= '9':
		return b - '0', true
	case b >= 'a' && b <= 'f':
		return b - 'a' + 10, true
	case b >= 'A' && b <= 'F':
		return b - 'A' + 10, true
	default:
		return 0, false
	}
}

// Call executes an encrypted JSON-RPC 2.0 request over POST /rpc.
func (c *Client) Call(ctx context.Context, method string, params any) (json.RawMessage, error) {
	key, _ := c.PairingKey()
	if len(key) != 32 {
		return nil, driver.ErrUnsupported
	}
	id := c.rpcSeq.Add(1)
	reqObj := map[string]any{
		"jsonrpc": "2.0",
		"method":  method,
		"id":      id,
	}
	if params != nil {
		reqObj["params"] = params
	}
	plainReq, err := json.Marshal(reqObj)
	if err != nil {
		return nil, err
	}
	nonce, err := RandomBytes(16)
	if err != nil {
		return nil, err
	}
	env, err := SealRequestEnvelope(key, nonce, time.Now().Unix(), plainReq)
	if err != nil {
		return nil, err
	}
	bodyBytes, err := json.Marshal(env)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.baseURL+"/rpc", bytes.NewReader(bodyBytes))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	c.attachCloudflareHeaders(req)

	resp, err := c.http.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	rawResp, err := io.ReadAll(io.LimitReader(resp.Body, 32<<20))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("rpc HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(rawResp)))
	}

	var respEnv ResponseEnvelope
	if err := json.Unmarshal(rawResp, &respEnv); err != nil {
		return nil, fmt.Errorf("decode response envelope: %w", err)
	}
	plainResp, err := OpenResponseEnvelope(respEnv, key, nonce)
	if err != nil {
		return nil, err
	}
	var rpcResp struct {
		Result json.RawMessage `json:"result"`
		Error  *RPCError       `json:"error"`
	}
	if err := json.Unmarshal(plainResp, &rpcResp); err != nil {
		return nil, fmt.Errorf("decode json-rpc payload: %w", err)
	}
	if rpcResp.Error != nil {
		if rpcResp.Error.IsPausedByOwner() {
			return nil, fmt.Errorf("%w: %w", driver.ErrPausedOwner, rpcResp.Error)
		}
		return nil, rpcResp.Error
	}
	return rpcResp.Result, nil
}

// OpenStream mints a stream_ticket over encrypted /rpc and opens GET /stream.
func (c *Client) OpenStream(ctx context.Context, opts driver.StreamOptions) (driver.Stream, error) {
	key, myTok := c.PairingKey()
	if len(key) != 32 {
		return nil, errors.New("pairing key required for /stream")
	}

	rawTicket, err := c.Call(ctx, "stream_ticket", nil)
	if err != nil {
		return nil, err
	}
	var ticketResp struct {
		Ticket string `json:"ticket"`
	}
	if err := json.Unmarshal(rawTicket, &ticketResp); err != nil || ticketResp.Ticket == "" {
		return nil, errors.New("stream_ticket returned invalid ticket")
	}

	q := url.Values{}
	q.Set("ticket", ticketResp.Ticket)
	if opts.Quality != "" {
		q.Set("quality", opts.Quality)
	} else {
		q.Set("quality", "medium")
	}
	if opts.Codec != "" {
		q.Set("codec", opts.Codec)
	} else {
		q.Set("codec", "h264")
	}
	if opts.Encrypt {
		q.Set("enc", "1")
	}
	q.Set("ack", "1")

	streamCtx, cancel := context.WithCancel(ctx)
	req, err := http.NewRequestWithContext(streamCtx, http.MethodGet, c.baseURL+"/stream?"+q.Encode(), nil)
	if err != nil {
		cancel()
		return nil, err
	}
	c.attachCloudflareHeaders(req)
	resp, err := c.streamHTTP.Do(req)
	if err != nil {
		cancel()
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		resp.Body.Close()
		cancel()
		return nil, fmt.Errorf("/stream HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}

	st := &loopctrlStream{
		client:     c,
		pairingKey: key,
		myTok:      myTok,
		resp:       resp,
		cancel:     cancel,
		events:     make(chan driver.StreamEvent, 64),
		done:       make(chan struct{}),
	}
	go st.readLoop(streamCtx)
	return st, nil
}

type loopctrlStream struct {
	client     *Client
	pairingKey []byte
	myTok      string
	resp       *http.Response
	cancel     context.CancelFunc
	events     chan driver.StreamEvent
	done       chan struct{}
	closeOnce  sync.Once

	mu       sync.Mutex
	viewerID string
	lastTS   uint64
}

func (s *loopctrlStream) Events() <-chan driver.StreamEvent { return s.events }

func (s *loopctrlStream) RequestKeyFrame(ctx context.Context) error {
	s.mu.Lock()
	viewer := s.viewerID
	ts := s.lastTS
	s.mu.Unlock()
	if viewer == "" {
		return nil
	}
	_, err := s.client.Call(ctx, "stream_ack", map[string]any{
		"viewer": viewer,
		"ts":     ts,
		"key":    true,
	})
	return err
}

func (s *loopctrlStream) Close() error {
	s.closeOnce.Do(func() {
		s.cancel()
		_ = s.resp.Body.Close()
	})
	<-s.done
	return nil
}

func (s *loopctrlStream) readLoop(ctx context.Context) {
	defer close(s.done)
	defer close(s.events)
	defer s.resp.Body.Close()

	r := bufio.NewReaderSize(s.resp.Body, 64*1024)
	var streamKey []byte
	var counter uint64
	var lastAck time.Time
	var minDelta time.Duration
	var hasMinDelta bool

	emit := func(ev driver.StreamEvent) bool {
		select {
		case s.events <- ev:
			return true
		case <-ctx.Done():
			return false
		}
	}

	for {
		var hdr [5]byte
		if _, err := io.ReadFull(r, hdr[:]); err != nil {
			if ctx.Err() == nil && !errors.Is(err, io.EOF) {
				emit(driver.StreamEvent{Err: err})
			}
			return
		}
		length := binary.BigEndian.Uint32(hdr[:4])
		if length == 0 || length > 32<<20 {
			emit(driver.StreamEvent{Err: fmt.Errorf("invalid stream message length: %d", length)})
			return
		}
		msgType := hdr[4]
		payload := make([]byte, int(length)-1)
		if _, err := io.ReadFull(r, payload); err != nil {
			if ctx.Err() == nil {
				emit(driver.StreamEvent{Err: err})
			}
			return
		}

		// type 0 (HELLO) is always plaintext.
		if msgType == 0 {
			var hello struct {
				V      int    `json:"v"`
				Enc    string `json:"enc"`
				Salt   string `json:"salt"`
				Viewer string `json:"viewer"`
			}
			if err := json.Unmarshal(payload, &hello); err != nil {
				emit(driver.StreamEvent{Err: fmt.Errorf("invalid HELLO: %w", err)})
				return
			}
			s.mu.Lock()
			s.viewerID = hello.Viewer
			s.mu.Unlock()
			if hello.Enc == "aes-256-gcm" {
				saltBytes, err := decodeHexBytes(hello.Salt)
				if err != nil {
					emit(driver.StreamEvent{Err: fmt.Errorf("invalid HELLO salt: %w", err)})
					return
				}
				streamKey = DeriveStreamKey(s.pairingKey, saltBytes)
				counter = 0
			} else {
				streamKey = nil
			}
			continue
		}

		if streamKey != nil {
			plain, err := OpenStreamPayload(streamKey, counter, msgType, payload)
			if err != nil {
				emit(driver.StreamEvent{Err: fmt.Errorf("stream decrypt failed: %w", err)})
				return
			}
			counter++
			payload = plain
		}

		switch msgType {
		case 1: // CONFIG
			var rawCfg struct {
				Codec       string  `json:"codec"`
				Width       int     `json:"width"`
				Height      int     `json:"height"`
				PointWidth  float64 `json:"point_width"`
				PointHeight float64 `json:"point_height"`
				CropWidth   int     `json:"crop_width"`
				CropHeight  int     `json:"crop_height"`
				Description string  `json:"description"`
			}
			if err := json.Unmarshal(payload, &rawCfg); err != nil {
				emit(driver.StreamEvent{Err: fmt.Errorf("invalid CONFIG: %w", err)})
				return
			}
			desc, _ := base64.StdEncoding.DecodeString(rawCfg.Description)
			if !emit(driver.StreamEvent{Config: &driver.StreamConfig{
				Codec:       rawCfg.Codec,
				Width:       rawCfg.Width,
				Height:      rawCfg.Height,
				PointWidth:  rawCfg.PointWidth,
				PointHeight: rawCfg.PointHeight,
				CropWidth:   rawCfg.CropWidth,
				CropHeight:  rawCfg.CropHeight,
				Description: desc,
			}}) {
				return
			}

		case 2: // FRAME: flags(u8) | ts(u64) | access unit
			if len(payload) < 9 {
				continue
			}
			flags := payload[0]
			ts := binary.BigEndian.Uint64(payload[1:9])
			au := payload[9:]

			s.mu.Lock()
			s.lastTS = ts
			viewer := s.viewerID
			s.mu.Unlock()

			// Track one-way queueing delay for stream_ack congestion feedback.
			delta := time.Since(time.UnixMicro(int64(ts)))
			if !hasMinDelta || delta < minDelta {
				minDelta = delta
				hasMinDelta = true
			}
			queueMS := max(0.0, float64((delta - minDelta).Milliseconds()))
			if viewer != "" && time.Since(lastAck) >= 350*time.Millisecond {
				lastAck = time.Now()
				go func(v string, frameTS uint64, q float64) {
					ackCtx, ackCancel := context.WithTimeout(ctx, 4*time.Second)
					defer ackCancel()
					_, _ = s.client.Call(ackCtx, "stream_ack", map[string]any{
						"viewer":   v,
						"ts":       frameTS,
						"queue_ms": q,
					})
				}(viewer, ts, queueMS)
			}

			if !emit(driver.StreamEvent{Frame: &driver.StreamFrame{
				Keyframe:    (flags & 1) != 0,
				TimestampUS: ts,
				Data:        au,
			}}) {
				return
			}

		case 3: // STATE
			var st driver.StreamState
			if err := json.Unmarshal(payload, &st); err != nil {
				continue
			}
			for _, p := range st.People {
				if p.Kind == "person" && p.Operating && p.Tok != s.myTok {
					st.HumanOperating = true
					break
				}
			}
			if !emit(driver.StreamEvent{State: &st}) {
				return
			}

		case 4: // ACTION
			var act driver.StreamAction
			if err := json.Unmarshal(payload, &act); err != nil {
				continue
			}
			if !emit(driver.StreamEvent{Action: &act}) {
				return
			}

		case 5: // AUDIO: flags(u8) | ts(u64) | AAC-ELD access unit
			if len(payload) < 9 {
				continue
			}
			if !emit(driver.StreamEvent{Audio: &driver.AudioFrame{
				TimestampUS: binary.BigEndian.Uint64(payload[1:9]),
				Data:        append([]byte(nil), payload[9:]...),
			}}) {
				return
			}
		}
	}
}

func decodeHexBytes(s string) ([]byte, error) {
	if len(s)%2 != 0 {
		return nil, errors.New("odd hex length")
	}
	out := make([]byte, len(s)/2)
	for i := range len(out) {
		hi, ok1 := unhex(s[2*i])
		lo, ok2 := unhex(s[2*i+1])
		if !ok1 || !ok2 {
			return nil, errors.New("invalid hex")
		}
		out[i] = (hi << 4) | lo
	}
	return out, nil
}
