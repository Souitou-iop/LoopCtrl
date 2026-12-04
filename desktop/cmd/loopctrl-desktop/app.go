package main

import (
	"context"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/agents"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/api"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/approval"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver/loopctrl"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/history"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/mcp"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/policy"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/webmirror"
	"github.com/Souitou-iop/LoopCtrl/desktop/ui"
)

func runApp(args []string) int {
	home, _ := os.UserHomeDir()
	defaultData := filepath.Join(home, ".loopctrl", "desktop")

	fs := flag.NewFlagSet("app", flag.ContinueOnError)
	useFake := fs.Bool("fake", false, "Enable simulated fake iPhone")
	noDesktopDirect := fs.Bool("no-desktop-direct", false, "Disable Pinky Desktop Direct USB/Wi-Fi discovery")
	useMDNS := fs.Bool("mdns", false, "Enable LAN mDNS discovery (_loopctrl._tcp.local)")
	relayURL := fs.String("relay-url", os.Getenv("LOOPCTRL_RELAY_URL"), "LoopCtrl Relay base URL")
	relayToken := fs.String("relay-token", envFirst("LOOPCTRL_RELAY_TOKEN", "LOOPCTRL_RELAY_OPERATOR_TOKEN"), "LoopCtrl Relay operator token")
	polPreset := fs.String("policy", "payments", "Policy preset: payments | payments_messages_deletions | every_action")
	dataDir := fs.String("data-dir", defaultData, "Persistent desktop data directory (history, recordings, backups)")
	recordOn := fs.Bool("record", true, "Record agent task video (fMP4, pauses on locked/blocked/takeover)")
	retentionDays := fs.Int("retention-days", 30, "Prune history tasks older than N days on startup (0 disables)")
	httpAddr := fs.String("http", "", "Optional loopback Streamable HTTP MCP listen address (e.g. 127.0.0.1:17465)")
	controlAddr := fs.String("control-addr", "", "Optional loopback Control API listen address")
	mirrorOn := fs.Bool("mirror", false, "Enable loopback WebMirror server")
	mirrorAddr := fs.String("mirror-addr", webmirror.DefaultAddr, "WebMirror listen address")
	theme := fs.String("theme", "", "Force UI theme: light | dark | empty (follow system)")
	startPage := fs.String("start-page", "", "Initial UI page: phones | activity | settings | add-phone")
	background := fs.Bool("background", false, "Start hidden in menu bar / tray")
	noTray := fs.Bool("no-tray", false, "Disable tray / menu bar icon")
	shortcut := fs.String("shortcut", "", "Global Stop-all accelerator ('-' disables)")
	mcpToken := fs.String("mcp-token", "", "Bearer token for MCP HTTP (random if omitted)")
	ctrlToken := fs.String("control-token", "", "Bearer token for Control API (random if omitted)")
	var devices stringListFlag
	fs.Var(&devices, "device", "Explicit LoopCtrl phone endpoint (repeatable)")
	if err := fs.Parse(args); err != nil {
		return 2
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

	gw := gateway.New(gateway.Options{
		Providers:        providers,
		Policy:           policy.DefaultEngine(policy.Preset(*polPreset)),
		ApprovalMode:     approval.ModeLocal,
		History:          hist,
		RecordingEnabled: *recordOn,
	})
	defer gw.Close()

	var servers []*http.Server
	if *httpAddr != "" {
		tok := *mcpToken
		if tok == "" {
			tok = randomToken(16)
		}
		if ln, err := net.Listen("tcp", *httpAddr); err == nil {
			srv := &http.Server{Handler: mcp.New(gw, version, mcp.ProfileFull).HTTPHandler(tok)}
			servers = append(servers, srv)
			go func() { _ = srv.Serve(ln) }()
		} else {
			fmt.Fprintf(os.Stderr, "listen mcp %s: %v\n", *httpAddr, err)
			return 1
		}
	}
	if *controlAddr != "" {
		tok := *ctrlToken
		if tok == "" {
			tok = randomToken(16)
		}
		if ln, err := net.Listen("tcp", *controlAddr); err == nil {
			h := api.NewHandler(api.Options{
				Gateway: gw,
				Relay:   relayClient,
				OpKeyID: opID.KeyID,
				OpName:  opID.Name,
				Token:   tok,
			})
			srv := &http.Server{Handler: h}
			servers = append(servers, srv)
			go func() { _ = srv.Serve(ln) }()
		} else {
			fmt.Fprintf(os.Stderr, "listen control %s: %v\n", *controlAddr, err)
			return 1
		}
	}

	var viewURL, controlURL string
	if *mirrorOn {
		ln, err := net.Listen("tcp", *mirrorAddr)
		if err != nil {
			fmt.Fprintf(os.Stderr, "listen mirror %s: %v\n", *mirrorAddr, err)
			return 1
		}
		wm := webmirror.New(webmirror.Options{
			Source:       gw,
			AllowControl: true,
			AllowEmbed:   true,
		})
		srv := &http.Server{Handler: wm.Handler()}
		servers = append(servers, srv)
		go func() { _ = srv.Serve(ln) }()
		base := "http://" + ln.Addr().String()
		viewURL = base + "/#token=" + wm.ViewToken()
		if wm.ControlToken() != "" {
			controlURL = base + "/#token=" + wm.ControlToken()
		}
	}

	defer func() {
		shutCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		for _, s := range servers {
			_ = s.Shutdown(shutCtx)
		}
	}()

	var createRelayEnroll func(context.Context, string) (string, error)
	if relayClient != nil {
		createRelayEnroll = func(ctx context.Context, label string) (string, error) {
			var ops []loopctrl.RelayOperator
			if opID.KeyID != "" {
				ops = append(ops, loopctrl.RelayOperator{Name: opID.Name, KeyID: opID.KeyID})
			}
			resp, err := relayClient.CreateEnrollment(ctx, loopctrl.EnrollmentRequest{
				Operators:    ops,
				Organization: label,
				ExpiresIn:    600,
			})
			if err != nil {
				return "", err
			}
			return resp.Invite, nil
		}
	}

	err := ui.Run(gw, ui.Options{
		Version:    version,
		Theme:      *theme,
		Shortcut:   *shortcut,
		NoTray:     *noTray,
		Hidden:     *background,
		StartPage:  *startPage,
		DataDir:    *dataDir,
		AgentSetup: &agents.Setup{Env: agents.Env{DataDir: *dataDir}},
		WebMirrorURLs: func() (string, string) {
			return viewURL, controlURL
		},
		RunPairUSB: func(ctx context.Context) (string, error) {
			cli := loopctrl.NewPairCLI("")
			var detail string
			err := cli.Pair(ctx, "", false, func(ev loopctrl.PairEvent) {
				if ev.Detail != "" {
					detail = ev.Detail
				} else if ev.UDID != "" {
					detail = ev.UDID
				}
			})
			if err != nil {
				return "", err
			}
			if detail == "" {
				detail = "pairing complete"
			}
			return detail, nil
		},
		CreateRelayEnroll: createRelayEnroll,
	})
	if err != nil {
		fmt.Fprintf(os.Stderr, "desktop ui error: %v\n", err)
		return 1
	}
	return 0
}
