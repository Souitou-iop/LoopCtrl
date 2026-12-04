package main

import (
	"bufio"
	"bytes"
	"context"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/mcp"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/policy"
)

func runMCP(args []string) int {
	fs := flag.NewFlagSet("mcp", flag.ContinueOnError)
	useFake := fs.Bool("fake", false, "Enable simulated fake iPhone")
	useMDNS := fs.Bool("mdns", false, "Enable LAN mDNS discovery")
	relayURL := fs.String("relay-url", os.Getenv("LOOPCTRL_RELAY_URL"), "LoopCtrl Relay base URL")
	relayToken := fs.String("relay-token", envFirst("LOOPCTRL_RELAY_TOKEN", "LOOPCTRL_RELAY_OPERATOR_TOKEN"), "LoopCtrl Relay operator token")
	polPreset := fs.String("policy", "payments", "Policy preset: payments | payments_messages_deletions | every_action")
	profileStr := fs.String("profile", "full", "MCP tool profile: full | compact")
	agentName := fs.String("agent", "MCP Agent", "Default agent display name")
	mcpURL := fs.String("mcp-url", "", "Proxy stdio MCP to a running daemon HTTP /mcp endpoint")
	mcpToken := fs.String("mcp-token", "", "Bearer token for --mcp-url")
	var devices stringListFlag
	fs.Var(&devices, "device", "Explicit LoopCtrl phone endpoint (repeatable)")
	if err := fs.Parse(args); err != nil {
		return 2
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	if *mcpURL != "" {
		if err := proxyStdioToHTTP(ctx, *mcpURL, *mcpToken, os.Stdin, os.Stdout); err != nil {
			fmt.Fprintf(os.Stderr, "mcp proxy error: %v\n", err)
			return 1
		}
		return 0
	}

	providers, _, _ := buildProviders(*useFake, devices, *useMDNS, *relayURL, *relayToken)
	gw := gateway.New(gateway.Options{
		Providers: providers,
		Policy:    policy.DefaultEngine(policy.Preset(*polPreset)),
	})
	defer gw.Close()

	prof := mcp.ProfileFull
	if *profileStr == "compact" {
		prof = mcp.ProfileCompact
	}
	srv := mcp.New(gw, version, prof)
	if err := srv.ServeStdio(ctx, *agentName, os.Stdin, os.Stdout); err != nil {
		fmt.Fprintf(os.Stderr, "mcp error: %v\n", err)
		return 1
	}
	return 0
}

func proxyStdioToHTTP(ctx context.Context, targetURL, token string, r io.Reader, w io.Writer) error {
	hc := &http.Client{Timeout: 90 * time.Second}
	scanner := bufio.NewScanner(r)
	scanner.Buffer(make([]byte, 0, 64*1024), 16<<20)
	var sessionID string

	for scanner.Scan() {
		line := bytes.TrimSpace(scanner.Bytes())
		if len(line) == 0 {
			continue
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, targetURL, bytes.NewReader(line))
		if err != nil {
			return err
		}
		req.Header.Set("Content-Type", "application/json")
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		if sessionID != "" {
			req.Header.Set("Mcp-Session-Id", sessionID)
		}
		resp, err := hc.Do(req)
		if err != nil {
			return err
		}
		if sid := resp.Header.Get("Mcp-Session-Id"); sid != "" {
			sessionID = sid
		}
		body, rerr := io.ReadAll(resp.Body)
		resp.Body.Close()
		if rerr != nil {
			return rerr
		}
		body = bytes.TrimSpace(body)
		if len(body) > 0 && resp.StatusCode == http.StatusOK {
			_, _ = w.Write(append(body, '\n'))
		}
	}
	if sessionID != "" {
		delReq, err := http.NewRequestWithContext(context.Background(), http.MethodDelete, targetURL, nil)
		if err == nil {
			if token != "" {
				delReq.Header.Set("Authorization", "Bearer "+token)
			}
			delReq.Header.Set("Mcp-Session-Id", sessionID)
			if resp, derr := hc.Do(delReq); derr == nil {
				resp.Body.Close()
			}
		}
	}
	return scanner.Err()
}
