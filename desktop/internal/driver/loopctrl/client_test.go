package loopctrl

import (
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
)

type mockPhoneServer struct {
	t           *testing.T
	deviceID    string
	name        string
	pairingKey  []byte
	mu          sync.Mutex
	streamAcks  int
	lastMethods []string
}

func newMockPhoneServer(t *testing.T) (*mockPhoneServer, *httptest.Server) {
	t.Helper()
	key := make([]byte, 32)
	for i := range key {
		key[i] = byte(i + 10)
	}
	m := &mockPhoneServer{
		t:          t,
		deviceID:   "dev-iphone-17",
		name:       "iPhone 17 Pro",
		pairingKey: key,
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/whoami", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(WhoamiInfo{
			DeviceID:        m.deviceID,
			Name:            m.name,
			ProtocolVersion: 1,
			ServerVersion:   "1.98.44",
			ControlEngine:   "coredevice",
			Via:             "lan",
		})
	})

	mux.HandleFunc("/pair", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			ClientName string `json:"client_name"`
			Pub        string `json:"pub"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, "bad json", 400)
			return
		}
		pubBytes, err := base64.StdEncoding.DecodeString(req.Pub)
		if err != nil || len(pubBytes) != 32 {
			http.Error(w, "bad pub", 400)
			return
		}
		devPriv, err := GenerateX25519Key()
		if err != nil {
			http.Error(w, "keygen", 500)
			return
		}
		ctHex, err := WrapPairKey(devPriv, pubBytes, m.pairingKey)
		if err != nil {
			http.Error(w, "wrap", 500)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"tok":         TokenID(m.pairingKey),
			"client_name": req.ClientName,
			"pub":         base64.StdEncoding.EncodeToString(devPriv.PublicKey().Bytes()),
			"token_ct":    ctHex,
		})
	})

	mux.HandleFunc("/rpc", func(w http.ResponseWriter, r *http.Request) {
		var env Envelope
		if err := json.NewDecoder(r.Body).Decode(&env); err != nil {
			http.Error(w, "bad env", 400)
			return
		}
		plain, nonce, err := OpenRequestEnvelope(env, m.pairingKey)
		if err != nil {
			http.Error(w, "mac fail", 401)
			return
		}
		var rpcReq struct {
			Method string         `json:"method"`
			Params map[string]any `json:"params"`
			ID     any            `json:"id"`
		}
		_ = json.Unmarshal(plain, &rpcReq)

		m.mu.Lock()
		m.lastMethods = append(m.lastMethods, rpcReq.Method)
		if rpcReq.Method == "stream_ack" {
			m.streamAcks++
		}
		m.mu.Unlock()

		var result any
		switch rpcReq.Method {
		case "device_info":
			result = map[string]any{
				"device_name":  m.name,
				"model":        "iPhone17,1",
				"orientation":  "portrait",
				"point_width":  402.0,
				"point_height": 874.0,
				"scale":        3.0,
				"system": map[string]any{
					"screen_locked":  false,
					"foreground_app": "net.whatsapp.WhatsApp",
				},
				"core": map[string]any{
					"tree_available": true,
				},
			}
		case "page_source":
			result = map[string]any{
				"source": strings.Join([]string{
					"Application, label: 'WhatsApp', id: 'net.whatsapp.WhatsApp', {{0, 0}, {402, 874}}",
					"  Button, label: 'Send', id: 'sendBtn', {{320, 780}, {60, 40}}",
				}, "\n"),
			}
		case "tap", "stream_ack":
			result = map[string]any{"ok": true}
		case "stream_ticket":
			result = map[string]any{"ticket": "tk-123", "expires_in": 60}
		default:
			result = map[string]any{"ok": true}
		}

		respBytes, _ := json.Marshal(map[string]any{
			"jsonrpc": "2.0",
			"result":  result,
			"id":      rpcReq.ID,
		})
		respEnv, _ := SealResponseEnvelope(m.pairingKey, nonce, respBytes)
		_ = json.NewEncoder(w).Encode(respEnv)
	})

	mux.HandleFunc("/stream", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("ticket") != "tk-123" {
			http.Error(w, "unauthorized", 401)
			return
		}
		w.WriteHeader(http.StatusOK)
		salt := []byte{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
		sKey := DeriveStreamKey(m.pairingKey, salt)

		writeMsg := func(msgType byte, payload []byte) {
			var hdr [5]byte
			binary.BigEndian.PutUint32(hdr[:4], uint32(len(payload)+1))
			hdr[4] = msgType
			_, _ = w.Write(hdr[:])
			_, _ = w.Write(payload)
		}

		hello, _ := json.Marshal(map[string]any{
			"v":      1,
			"enc":    "aes-256-gcm",
			"salt":   hex.EncodeToString(salt),
			"viewer": "vw-1",
		})
		writeMsg(0, hello)

		var ctr uint64
		sendEncrypted := func(msgType byte, plain []byte) {
			sealed, _ := SealStreamPayload(sKey, ctr, msgType, plain)
			ctr++
			writeMsg(msgType, sealed)
		}

		cfgJSON, _ := json.Marshal(map[string]any{
			"codec":        "avc1.64002a",
			"width":        720,
			"height":       1560,
			"point_width":  402,
			"point_height": 874,
			"description":  base64.StdEncoding.EncodeToString([]byte{1, 2, 3, 4}),
		})
		sendEncrypted(1, cfgJSON)

		framePayload := make([]byte, 9+4)
		framePayload[0] = 1 // keyframe
		binary.BigEndian.PutUint64(framePayload[1:9], uint64(time.Now().UnixMicro()))
		copy(framePayload[9:], []byte{0, 0, 0, 2, 0x65, 0x88})
		sendEncrypted(2, framePayload)

		// Broadcast a STATE showing a remote /remote browser human operating!
		stateJSON, _ := json.Marshal(map[string]any{
			"paused": false,
			"lan":    []string{"192.168.1.99:8300"},
			"people": []map[string]any{
				{
					"tok":       "deadbeef",
					"name":      "Browser",
					"kind":      "person",
					"watching":  true,
					"operating": true,
				},
			},
		})
		sendEncrypted(3, stateJSON)
	})

	srv := httptest.NewServer(mux)
	return m, srv
}

func TestClientPairRPCObserveAndEncryptedStream(t *testing.T) {
	mock, srv := newMockPhoneServer(t)
	defer srv.Close()

	cl := NewClient(ClientConfig{
		BaseURL:       srv.URL,
		ClientName:    "test-desktop",
		TransportKind: driver.TransportLAN,
		HTTPClient:    srv.Client(),
	})

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	who, err := cl.Whoami(ctx)
	if err != nil || who.DeviceID != mock.deviceID {
		t.Fatalf("Whoami failed: who=%+v err=%v", who, err)
	}

	priv, err := GenerateX25519Key()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := cl.Pair(ctx, "test-desktop", priv); err != nil {
		t.Fatalf("Pair failed: %v", err)
	}

	dev := NewDevice(driver.Info{
		ID:        who.DeviceID,
		Platform:  driver.PlatformIOS,
		Name:      who.Name,
		Transport: driver.TransportLAN,
		State:     driver.StateOnline,
	}, cl)

	scr, err := dev.Observe(ctx, driver.ObserveOptions{VisibleOnly: true})
	if err != nil {
		t.Fatalf("Observe failed: %v", err)
	}
	if scr.BundleID != "net.whatsapp.WhatsApp" || len(scr.Elements) != 2 {
		t.Fatalf("unexpected screen: %+v", scr)
	}

	stream, err := dev.OpenStream(ctx, driver.StreamOptions{Quality: "medium", Codec: "h264", Encrypt: true})
	if err != nil {
		t.Fatalf("OpenStream failed: %v", err)
	}
	defer stream.Close()

	var gotConfig, gotFrame, gotHuman bool
	for ev := range stream.Events() {
		if ev.Err != nil {
			t.Fatalf("stream error: %v", ev.Err)
		}
		if ev.Config != nil {
			gotConfig = true
		}
		if ev.Frame != nil && ev.Frame.Keyframe {
			gotFrame = true
		}
		if ev.State != nil && ev.State.HumanOperating {
			gotHuman = true
		}
	}
	if !gotConfig || !gotFrame || !gotHuman {
		t.Fatalf("missing stream events: cfg=%v frame=%v human=%v", gotConfig, gotFrame, gotHuman)
	}
}
