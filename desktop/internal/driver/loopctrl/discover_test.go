package loopctrl

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
)

func TestProviderDeduplicatesAndPrefersFasterTransport(t *testing.T) {
	// Mock USB/loopback server vs Relay device for the same device_id.
	usbMux := http.NewServeMux()
	usbMux.HandleFunc("/whoami", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(WhoamiInfo{
			DeviceID: "dev-shared",
			Name:     "iPhone 17",
		})
	})
	usbSrv := httptest.NewServer(usbMux)
	defer usbSrv.Close()

	relayMux := http.NewServeMux()
	relayMux.HandleFunc("/v1/admin/devices", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"devices": []RelayDevice{
				{
					DeviceID:  "dev-shared",
					Name:      "iPhone 17",
					PublicURL: "https://shared.relay.example.com",
					Online:    true,
				},
				{
					DeviceID:  "dev-relay-only",
					Name:      "US TikTok Phone",
					PublicURL: "https://us1.relay.example.com",
					Online:    true,
				},
			},
		})
	})
	relaySrv := httptest.NewServer(relayMux)
	defer relaySrv.Close()

	store := NewTokenStore(filepath.Join(t.TempDir(), "token.json"))
	key := make([]byte, 32)
	if err := store.SaveKey("dev-shared", "iPhone 17", usbSrv.URL, key); err != nil {
		t.Fatal(err)
	}

	p := NewProvider(ProviderOptions{
		Endpoints: []string{usbSrv.URL},
		Relay: NewRelayClient(RelayConfig{
			BaseURL:    relaySrv.URL,
			HTTPClient: relaySrv.Client(),
		}),
		Store:      store,
		HTTPClient: usbSrv.Client(),
	})

	infos, err := p.Discover(context.Background())
	if err != nil {
		t.Fatalf("Discover failed: %v", err)
	}
	if len(infos) != 2 {
		t.Fatalf("got %d devices, want 2: %+v", len(infos), infos)
	}

	byID := map[string]driver.Info{}
	for _, info := range infos {
		byID[info.ID] = info
	}
	// usbSrv listens on 127.0.0.1 -> TransportUSB should beat TransportRelay.
	if byID["dev-shared"].Transport != driver.TransportUSB || byID["dev-shared"].State != driver.StateOnline {
		t.Fatalf("expected dev-shared to prefer USB online, got %+v", byID["dev-shared"])
	}
	if byID["dev-relay-only"].Transport != driver.TransportRelay || byID["dev-relay-only"].State != driver.StateUnauthorized {
		t.Fatalf("expected dev-relay-only to be Relay unauthorized, got %+v", byID["dev-relay-only"])
	}
}

func TestClassifyEndpoint(t *testing.T) {
	if got := classifyEndpoint("http://127.0.0.1:8300", nil); got != driver.TransportUSB {
		t.Fatalf("127.0.0.1 got %s", got)
	}
	if got := classifyEndpoint("http://100.64.12.34:8300", nil); got != driver.TransportTailnet {
		t.Fatalf("100.64.x got %s", got)
	}
	if got := classifyEndpoint("http://192.168.1.44:8300", nil); got != driver.TransportLAN {
		t.Fatalf("192.168.x got %s", got)
	}
	if got := classifyEndpoint("https://abc.relay.example.com", nil); got != driver.TransportRelay {
		t.Fatalf("https got %s", got)
	}
}
