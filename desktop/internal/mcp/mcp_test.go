package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/approval"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver/fake"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/policy"
)

func TestMCPStdioAndCompactProfile(t *testing.T) {
	g := gateway.New(gateway.Options{
		Providers:    []driver.Provider{fake.NewProvider()},
		Policy:       policy.DefaultEngine(policy.PresetPaymentsOnly),
		ApprovalWait: 50 * time.Millisecond,
	})
	defer g.Close()

	compactSrv := New(g, "0.1.0", ProfileCompact)
	if got := len(compactSrv.Tools()); got != 10 {
		t.Fatalf("compact profile tool count = %d, want 10 (<=12)", got)
	}

	fullSrv := New(g, "0.1.0", ProfileFull)
	if got := len(fullSrv.Tools()); got != 22 {
		t.Fatalf("full profile tool count = %d, want 22", got)
	}

	reqLines := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","clientInfo":{"name":"test-agent"}}}`,
		`{"jsonrpc":"2.0","method":"notifications/initialized"}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"phone_connect","arguments":{"task":"Buy sample"}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"phone_launch","arguments":{"app":"TradeShop"}}}`,
		`{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"phone_tap","arguments":{"x":200,"y":760}}}`,
	}, "\n") + "\n"

	var out bytes.Buffer
	if err := fullSrv.ServeStdio(context.Background(), "agent", strings.NewReader(reqLines), &out); err != nil {
		t.Fatalf("ServeStdio failed: %v", err)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 5 {
		t.Fatalf("got %d responses, want 5:\n%s", len(lines), out.String())
	}
	if !strings.Contains(lines[4], "approval_pending") {
		t.Fatalf("expected approval_pending on Pay tap, got %s", lines[4])
	}
}

func TestMCPHTTPAuthSessionAndSessionless(t *testing.T) {
	g := gateway.New(gateway.Options{
		Providers:    []driver.Provider{fake.NewProvider()},
		ApprovalWait: 50 * time.Millisecond,
	})
	defer g.Close()

	h := New(g, "0.1.0", ProfileFull).HTTPHandler("secret-tok")
	srv := httptest.NewServer(h)
	defer srv.Close()

	// Missing auth -> 401.
	resp, err := http.Post(srv.URL+"/mcp", "application/json", strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"ping"}`))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d", resp.StatusCode)
	}

	// Browser Origin -> 403.
	reqOrigin, _ := http.NewRequest(http.MethodPost, srv.URL+"/mcp", strings.NewReader(`{}`))
	reqOrigin.Header.Set("Authorization", "Bearer secret-tok")
	reqOrigin.Header.Set("Origin", "https://evil.example.com")
	respOrigin, err := srv.Client().Do(reqOrigin)
	if err != nil {
		t.Fatal(err)
	}
	respOrigin.Body.Close()
	if respOrigin.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 on cross-origin, got %d", respOrigin.StatusCode)
	}

	// GET without session -> 405.
	reqGet, _ := http.NewRequest(http.MethodGet, srv.URL+"/mcp", nil)
	reqGet.Header.Set("Authorization", "Bearer secret-tok")
	respGet, err := srv.Client().Do(reqGet)
	if err != nil {
		t.Fatal(err)
	}
	respGet.Body.Close()
	if respGet.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405 on GET without session, got %d", respGet.StatusCode)
	}

	// Initialize + session reuse.
	post := func(sid, body string) (string, map[string]any) {
		req, _ := http.NewRequest(http.MethodPost, srv.URL+"/mcp", strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer secret-tok")
		req.Header.Set("User-Agent", "GrokBot/1.0")
		if sid != "" {
			req.Header.Set("Mcp-Session-Id", sid)
		}
		r, err := srv.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer r.Body.Close()
		var obj map[string]any
		_ = json.NewDecoder(r.Body).Decode(&obj)
		return r.Header.Get("Mcp-Session-Id"), obj
	}

	sid, _ := post("", `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"CY-Worker"}}}`)
	if sid == "" {
		t.Fatal("expected Mcp-Session-Id header on initialize")
	}

	// Sessionless client omitting Mcp-Session-Id should reuse the same UA session.
	_, res := post("", `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"phone_connect","arguments":{"task":"Check WhatsApp"}}}`)
	raw, _ := json.Marshal(res)
	if !strings.Contains(string(raw), "settled") {
		t.Fatalf("expected settled sessionless phone_connect, got %s", raw)
	}

	// Verify lease holds under that session.
	if devs := g.Devices(); len(devs) == 0 || devs[0].Status != gateway.DeviceWorking {
		t.Fatalf("expected device to be working, got %+v", devs)
	}
	_ = approval.DecisionAllowOnce
}
