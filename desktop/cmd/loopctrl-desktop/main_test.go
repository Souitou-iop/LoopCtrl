package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver/fake"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/mcp"
)

func TestCLIVersionAndMCPProxy(t *testing.T) {
	if code := runCLI([]string{"version"}); code != 0 {
		t.Fatalf("version exit=%d", code)
	}
	if code := runCLI([]string{"unknown"}); code != 2 {
		t.Fatalf("unknown exit=%d want 2", code)
	}

	g := gateway.New(gateway.Options{
		Providers:    []driver.Provider{fake.NewProvider()},
		ApprovalWait: 30 * time.Millisecond,
	})
	defer g.Close()
	srv := httptest.NewServer(mcp.New(g, version, mcp.ProfileFull).HTTPHandler("tok-1"))
	defer srv.Close()

	input := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"ProxyTest"}}}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`,
	}, "\n") + "\n"
	var out bytes.Buffer
	if err := proxyStdioToHTTP(context.Background(), srv.URL+"/mcp", "tok-1", strings.NewReader(input), &out); err != nil {
		t.Fatalf("proxyStdioToHTTP failed: %v", err)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 2 {
		t.Fatalf("got %d lines, want 2: %s", len(lines), out.String())
	}
	var resp map[string]any
	if err := json.Unmarshal([]byte(lines[1]), &resp); err != nil {
		t.Fatal(err)
	}
	if resp["result"] == nil {
		t.Fatalf("expected tools/list result, got %s", lines[1])
	}
}
