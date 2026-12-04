package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/api"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/approval"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver/fake"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver/loopctrl"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver/pinky"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/history"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/mcp"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/policy"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/webmirror"
)

type stringListFlag []string

func (s *stringListFlag) String() string { return strings.Join(*s, ",") }
func (s *stringListFlag) Set(v string) error {
	*s = append(*s, v)
	return nil
}

func runDaemon(args []string) int {
	fs := flag.NewFlagSet("daemon", flag.ContinueOnError)
	httpAddr := fs.String("http", "127.0.0.1:17465", "Streamable HTTP MCP listen address")
	controlAddr := fs.String("control-addr", "127.0.0.1:17467", "Control REST API listen address")
	mirrorOn := fs.Bool("mirror", false, "Enable loopback WebMirror server")
	mirrorAddr := fs.String("mirror-addr", webmirror.DefaultAddr, "WebMirror listen address")
	mirrorCtrl := fs.Bool("mirror-control", true, "Allow touch/key takeover from WebMirror")
	mirrorEmbed := fs.Bool("mirror-embed", false, "Allow WebMirror WebSocket embedding in Electron WebContentsView")
	useFake := fs.Bool("fake", false, "Enable simulated fake iPhone")
	useMDNS := fs.Bool("mdns", false, "Enable LAN mDNS discovery (_loopctrl._tcp.local)")
	relayURL := fs.String("relay-url", os.Getenv("LOOPCTRL_RELAY_URL"), "LoopCtrl Relay base URL")
	relayToken := fs.String("relay-token", envFirst("LOOPCTRL_RELAY_TOKEN", "LOOPCTRL_RELAY_OPERATOR_TOKEN"), "LoopCtrl Relay operator token")
	noDesktopDirect := fs.Bool("no-desktop-direct", false, "Disable Pinky Desktop Direct USB/Wi-Fi discovery")
	polPreset := fs.String("policy", "payments", "Policy preset: payments | payments_messages_deletions | every_action")
	appMode := fs.String("approval-mode", "local", "Approval mode: local | external")
	mcpProfile := fs.String("mcp-profile", "full", "MCP tool profile: full | compact")
	mcpToken := fs.String("mcp-token", "", "Bearer token for MCP HTTP (random if omitted)")
	ctrlToken := fs.String("control-token", "", "Bearer token for Control API (random if omitted)")
	eventsURL := fs.String("events-url", "", "Optional webhook URL for gateway events (e.g. CY-Horizon /events)")
	eventsToken := fs.String("events-token", os.Getenv("LOOPCTRL_EVENTS_TOKEN"), "Bearer token for --events-url")
	dataDir := fs.String("data-dir", "", "Optional persistent data dir for SQLite history and recordings")
	recordOn := fs.Bool("record", false, "Enable fMP4 task video recording (requires --data-dir)")
	retentionDays := fs.Int("retention-days", 30, "Prune history older than N days on startup (0 disables)")
	printReady := fs.Bool("print-ready", false, "Print single-line JSON readiness info on stdout")
	var devices stringListFlag
	fs.Var(&devices, "device", "Explicit LoopCtrl phone endpoint (repeatable)")
	if err := fs.Parse(args); err != nil {
		return 2
	}

	if *mcpToken == "" {
		*mcpToken = randomToken(16)
	}
	if *ctrlToken == "" {
		*ctrlToken = randomToken(16)
	}

	var hist *history.Store
	if strings.TrimSpace(*dataDir) != "" {
		var err error
		hist, err = history.Open(filepath.Join(*dataDir, "history"))
		if err != nil {
			fmt.Fprintf(os.Stderr, "open history store: %v\n", err)
			return 1
		}
		defer hist.Close()
		if *retentionDays > 0 {
			_, _ = hist.PruneOlderThan(time.Now().AddDate(0, 0, -*retentionDays))
		}
	}

	providers, relayClient, opID := buildProvidersWithDesktop(*useFake, devices, *useMDNS, *relayURL, *relayToken, !*noDesktopDirect)

	mode := approval.ModeLocal
	if *appMode == "external" {
		mode = approval.ModeExternal
	}
	gw := gateway.New(gateway.Options{
		Providers:        providers,
		Policy:           policy.DefaultEngine(policy.Preset(*polPreset)),
		ApprovalMode:     mode,
		History:          hist,
		RecordingEnabled: *recordOn,
		Webhook: gateway.WebhookConfig{
			URL:   *eventsURL,
			Token: *eventsToken,
		},
	})
	defer gw.Close()

	profile := mcp.ProfileFull
	if *mcpProfile == "compact" {
		profile = mcp.ProfileCompact
	}
	mcpSrv := mcp.New(gw, version, profile)

	var servers []*http.Server
	readyInfo := map[string]any{
		"ready":           true,
		"version":         version,
		"approval_mode":   string(mode),
		"mcp_profile":     string(profile),
		"history_enabled": hist != nil,
	}

	if *httpAddr != "" {
		ln, err := net.Listen("tcp", *httpAddr)
		if err != nil {
			fmt.Fprintf(os.Stderr, "listen mcp %s: %v\n", *httpAddr, err)
			return 1
		}
		srv := &http.Server{Handler: mcpSrv.HTTPHandler(*mcpToken)}
		servers = append(servers, srv)
		go func() { _ = srv.Serve(ln) }()
		readyInfo["mcp_url"] = "http://" + ln.Addr().String() + mcp.HTTPPath
		readyInfo["mcp_token"] = *mcpToken
	}

	if *controlAddr != "" {
		ln, err := net.Listen("tcp", *controlAddr)
		if err != nil {
			fmt.Fprintf(os.Stderr, "listen control %s: %v\n", *controlAddr, err)
			return 1
		}
		h := api.NewHandler(api.Options{
			Gateway: gw,
			Relay:   relayClient,
			OpKeyID: opID.KeyID,
			OpName:  opID.Name,
			Token:   *ctrlToken,
		})
		srv := &http.Server{Handler: h}
		servers = append(servers, srv)
		go func() { _ = srv.Serve(ln) }()
		readyInfo["control_url"] = "http://" + ln.Addr().String()
		readyInfo["control_token"] = *ctrlToken
	}

	if *mirrorOn {
		ln, err := net.Listen("tcp", *mirrorAddr)
		if err != nil {
			fmt.Fprintf(os.Stderr, "listen mirror %s: %v\n", *mirrorAddr, err)
			return 1
		}
		wm := webmirror.New(webmirror.Options{
			Source:       gw,
			AllowControl: *mirrorCtrl,
			AllowEmbed:   *mirrorEmbed,
		})
		srv := &http.Server{Handler: wm.Handler()}
		servers = append(servers, srv)
		go func() { _ = srv.Serve(ln) }()
		base := "http://" + ln.Addr().String()
		readyInfo["mirror_view_url"] = base + "/#token=" + wm.ViewToken()
		if wm.ControlToken() != "" {
			readyInfo["mirror_control_url"] = base + "/#token=" + wm.ControlToken()
		}
	}

	if *printReady {
		b, _ := json.Marshal(readyInfo)
		fmt.Println(string(b))
	} else {
		fmt.Fprintf(os.Stderr, "loopctrl-desktop daemon running (control=%v, mcp=%v)\n",
			readyInfo["control_url"], readyInfo["mcp_url"])
	}

	sigCtx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	<-sigCtx.Done()

	shutCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	for _, s := range servers {
		_ = s.Shutdown(shutCtx)
	}
	return 0
}

func buildProviders(
	useFake bool,
	endpoints []string,
	useMDNS bool,
	relayURL, relayToken string,
) ([]driver.Provider, *loopctrl.RelayClient, loopctrl.OperatorIdentity) {
	return buildProvidersWithDesktop(useFake, endpoints, useMDNS, relayURL, relayToken, true)
}

func buildProvidersWithDesktop(
	useFake bool,
	endpoints []string,
	useMDNS bool,
	relayURL, relayToken string,
	includeDesktopDirect bool,
) ([]driver.Provider, *loopctrl.RelayClient, loopctrl.OperatorIdentity) {
	var providers []driver.Provider
	if includeDesktopDirect {
		providers = append(providers, pinky.NewProvider(pinky.Options{WiFiMux: true, ReconnectWiFi: true, VerifyWiFi: true}))
	}
	if useFake {
		providers = append(providers, fake.NewProvider())
	}

	var rc *loopctrl.RelayClient
	var opID loopctrl.OperatorIdentity
	if relayURL != "" {
		rc = loopctrl.NewRelayClient(loopctrl.RelayConfig{
			BaseURL:              relayURL,
			OperatorToken:        relayToken,
			CFAccessClientID:     os.Getenv("CF_ACCESS_CLIENT_ID"),
			CFAccessClientSecret: os.Getenv("CF_ACCESS_CLIENT_SECRET"),
		})
		opID, _, _ = loopctrl.LoadOrCreateOperator("", "LoopCtrl Desktop")
	}

	if len(endpoints) > 0 || useMDNS || rc != nil {
		providers = append(providers, loopctrl.NewProvider(loopctrl.ProviderOptions{
			Endpoints:            endpoints,
			EnableMDNS:           useMDNS,
			Relay:                rc,
			CFAccessClientID:     os.Getenv("CF_ACCESS_CLIENT_ID"),
			CFAccessClientSecret: os.Getenv("CF_ACCESS_CLIENT_SECRET"),
			AutoPairLoopback:     true,
		}))
	}
	return providers, rc, opID
}

func envFirst(names ...string) string {
	for _, name := range names {
		if value := strings.TrimSpace(os.Getenv(name)); value != "" {
			return value
		}
	}
	return ""
}

func randomToken(nBytes int) string {
	b := make([]byte, nBytes)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}
