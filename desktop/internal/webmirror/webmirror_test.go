package webmirror

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver/fake"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
)

func TestWebMirrorViewControlAndTakeOver(t *testing.T) {
	g := gateway.New(gateway.Options{
		Providers: []driver.Provider{fake.NewProvider()},
	})
	defer g.Close()

	// Start an agent session so we can assert touch on WebMirror triggers TakeOver.
	ctx := context.Background()
	sess := g.OpenSession("CY-Horizon", false)
	defer sess.Close()
	if r := sess.Connect(ctx, gateway.ConnectRequest{Task: "Browse"}); r.Status != gateway.StatusSettled {
		t.Fatalf("Connect failed: %+v", r)
	}

	wm := New(Options{
		Source:       g,
		AllowControl: true,
		AllowEmbed:   true,
	})
	srv := httptest.NewServer(wm.Handler())
	defer srv.Close()

	// HTML page check + Funnel block.
	resp, err := http.Get(srv.URL + "/")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET / failed: resp=%v err=%v", resp, err)
	}
	resp.Body.Close()

	funnelReq, _ := http.NewRequest(http.MethodGet, srv.URL+"/", nil)
	funnelReq.Header.Set("Tailscale-Funnel-Request", "1")
	funnelResp, _ := srv.Client().Do(funnelReq)
	funnelResp.Body.Close()
	if funnelResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 on Tailscale-Funnel-Request, got %d", funnelResp.StatusCode)
	}

	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/ws"

	// 1. View-only connection receives config + frame, but sending touch disconnects it.
	viewConn, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatal(err)
	}
	helloView, _ := json.Marshal(map[string]any{"type": "hello", "token": wm.ViewToken()})
	if err := viewConn.Write(ctx, websocket.MessageText, helloView); err != nil {
		t.Fatal(err)
	}
	var gotBinary bool
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && !gotBinary {
		typ, _, err := viewConn.Read(ctx)
		if err != nil {
			t.Fatalf("viewConn read error: %v", err)
		}
		if typ == websocket.MessageBinary {
			gotBinary = true
		}
	}
	if !gotBinary {
		t.Fatal("expected binary video frame on view-only WebSocket")
	}
	// Sending touch on view-only token must fail/close.
	_ = viewConn.Write(ctx, websocket.MessageText, []byte(`{"type":"touch","a":"down","x":0.5,"y":0.5}`))
	_, _, err = viewConn.Read(ctx)
	if err == nil {
		t.Fatal("expected view-only connection to close on touch input")
	}
	_ = viewConn.CloseNow()

	// 2. Control connection triggers Gateway TakeOver on touch.
	ctrlConn, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer ctrlConn.CloseNow()
	helloCtrl, _ := json.Marshal(map[string]any{"type": "hello", "token": wm.ControlToken()})
	if err := ctrlConn.Write(ctx, websocket.MessageText, helloCtrl); err != nil {
		t.Fatal(err)
	}
	_, _, err = ctrlConn.Read(ctx) // ready
	if err != nil {
		t.Fatal(err)
	}
	if err := ctrlConn.Write(ctx, websocket.MessageText, []byte(`{"type":"touch","a":"down","x":0.5,"y":0.5}`)); err != nil {
		t.Fatal(err)
	}

	// Wait briefly for touch to hit Gateway.TakeOver.
	checkDeadline := time.Now().Add(time.Second)
	tookOver := false
	for time.Now().Before(checkDeadline) {
		if r := sess.Observe(ctx, "", false); r.Status == gateway.StatusUserTookOver || r.Status == gateway.StatusPaused {
			tookOver = true
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if !tookOver {
		t.Fatal("expected control touch on WebMirror to trigger agent TakeOver")
	}
}
