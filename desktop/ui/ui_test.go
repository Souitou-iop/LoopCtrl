package ui

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	mg "github.com/egoist/mygo/ui"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/agents"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/approval"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver/fake"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/history"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/policy"
)

type testApp struct {
	*app
	gw   *gateway.Gateway
	hist *history.Store
	mu   sync.Mutex
	q    []func()
}

func newTestHarness(t *testing.T, opt Options) *testApp {
	t.Helper()
	st, err := history.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })

	gw := gateway.New(gateway.Options{
		Providers:    []driver.Provider{fake.NewProvider()},
		Policy:       policy.DefaultEngine(policy.PresetPaymentsOnly),
		ApprovalMode: approval.ModeLocal,
		ApprovalWait: 20 * time.Millisecond,
		ApprovalTTL:  5 * time.Second,
		History:      st,
	})
	t.Cleanup(gw.Close)

	opt.NoTray = true
	opt.Shortcut = "-"
	if opt.ExportDir == "" {
		opt.ExportDir = t.TempDir()
	}

	ta := &testApp{
		app:  newApp(gw, opt),
		gw:   gw,
		hist: st,
	}
	ta.app.noVideo = true
	ta.app.postHook = func(fn func()) {
		ta.mu.Lock()
		ta.q = append(ta.q, fn)
		ta.mu.Unlock()
	}
	t.Cleanup(ta.app.end)
	ta.sync()
	return ta
}

func (ta *testApp) sync() {
	ta.mu.Lock()
	q := ta.q
	ta.q = nil
	ta.mu.Unlock()
	for _, fn := range q {
		fn()
	}
	ta.refreshData()
}

func hasText(tt *mg.Tester, want string) bool {
	for _, txt := range tt.Texts() {
		if strings.Contains(txt, want) {
			return true
		}
	}
	return false
}

func triggerFakePaymentApproval(t *testing.T, gw *gateway.Gateway) (*gateway.Session, string) {
	t.Helper()
	ctx := context.Background()
	sess := gw.OpenSession("Claude Code", false)
	t.Cleanup(sess.Close)

	if r := sess.Connect(ctx, gateway.ConnectRequest{Task: "Buy shipping label"}); r.Status != gateway.StatusSettled {
		t.Fatalf("Connect failed: %+v", r)
	}
	if r := sess.Launch(ctx, "", "TradeShop", "", ""); r.Status != gateway.StatusSettled {
		t.Fatalf("Launch failed: %+v", r)
	}
	pay := sess.Tap(ctx, gateway.TapParams{X: 200, Y: 760, HasCoords: true, Intent: "Pay $12.80"})
	if pay.Status != gateway.StatusApprovalPending || pay.ApprovalID == "" {
		t.Fatalf("expected approval_pending, got %+v", pay)
	}
	return sess, pay.ApprovalID
}

func TestUIApproveInRightPanel(t *testing.T) {
	ta := newTestHarness(t, Options{})
	sess, apID := triggerFakePaymentApproval(t, ta.gw)
	ta.sync()

	tt := mg.NewTester(ta.view, 1280, 820)
	for _, want := range []string{"iPhone 17 Pro (fake)", "Needs you", "Pay $12.80", "Stop all"} {
		if !hasText(tt, want) {
			t.Fatalf("expected %q in rendered UI: %q", want, tt.Texts())
		}
	}

	if err := tt.Click("Allow"); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		ta.sync()
		if len(ta.needs) == 0 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if len(ta.needs) != 0 {
		t.Fatalf("expected approval cleared after clicking Allow, remaining=%d", len(ta.needs))
	}

	paid := sess.Tap(context.Background(), gateway.TapParams{X: 200, Y: 760, HasCoords: true, Intent: "Pay $12.80", ApprovalID: apID})
	if paid.Status != gateway.StatusSettled {
		t.Fatalf("expected settled after UI approval, got %+v", paid)
	}
}

func TestUIDenyWithNote(t *testing.T) {
	ta := newTestHarness(t, Options{})
	_, apID := triggerFakePaymentApproval(t, ta.gw)
	ta.sync()

	ta.noting[apID] = true
	tt := mg.NewTester(ta.view, 1280, 820)
	if !hasText(tt, "Hide note") {
		t.Fatalf("expected note field open: %q", tt.Texts())
	}
	ta.notes[apID] = "Use cheaper shipping rate."
	tt.Frame()

	if err := tt.Click("Deny"); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		ta.sync()
		if len(ta.needs) == 0 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}

	detail, err := ta.hist.GetTask(ta.gw.Tasks()[0].ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(detail.Approvals) != 1 || detail.Approvals[0].Note != "Use cheaper shipping rate." {
		t.Fatalf("expected denial note persisted in history, got %+v", detail.Approvals)
	}
}

func TestUITakeOverHandBackAndStopAll(t *testing.T) {
	ta := newTestHarness(t, Options{})
	sess, _ := triggerFakePaymentApproval(t, ta.gw)
	ta.sync()

	tt := mg.NewTester(ta.view, 1280, 820)
	if err := tt.Click("Take over"); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		ta.sync()
		if ta.devices[0].Status == gateway.DeviceInControl {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	tt.Frame()
	if !hasText(tt, "You're in control") {
		t.Fatalf("expected takeover banner, got %q", tt.Texts())
	}

	if err := tt.Click("Hand back"); err != nil {
		t.Fatal(err)
	}
	for time.Now().Before(deadline) {
		ta.sync()
		if ta.devices[0].Status != gateway.DeviceInControl {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}

	// Stop all stops active session task.
	if err := tt.Click("Stop all"); err != nil {
		t.Fatal(err)
	}
	for time.Now().Before(deadline) {
		ta.sync()
		if ta.devices[0].TaskID == "" {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if r := sess.Observe(context.Background(), "fake-iphone-17", false); r.Status != gateway.StatusStopped {
		t.Fatalf("expected stopped status after Stop all, got %+v", r)
	}
	if ts := ta.gw.Tasks(); len(ts) == 0 || ts[0].Status != "stopped" {
		t.Fatalf("expected stopped task archived in gateway, got %+v", ts)
	}
}

func TestUIFloatingApprovalPanel(t *testing.T) {
	ta := newTestHarness(t, Options{})
	_, _ = triggerFakePaymentApproval(t, ta.gw)
	ta.sync()

	pt := mg.NewTester(ta.panelView, 400, 280)
	if !hasText(pt, "Needs you") || !hasText(pt, "Pay $12.80") {
		t.Fatalf("expected floating panel to show approval, got %q", pt.Texts())
	}
	if err := pt.Click("Allow for task"); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		ta.sync()
		if len(ta.needs) == 0 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if len(ta.needs) != 0 {
		t.Fatalf("expected approval resolved from floating panel")
	}
}

func TestUIAddPhoneAndRelayQR(t *testing.T) {
	ta := newTestHarness(t, Options{
		StartPage: "add-phone",
		CreateRelayEnroll: func(_ context.Context, label string) (string, error) {
			return fmt.Sprintf("https://relay.example.com/enroll?org=%s", label), nil
		},
	})
	ta.add.relayLabel = "ACME"
	tt := mg.NewTester(ta.view, 1280, 820)
	if !hasText(tt, "Add Phone") || !hasText(tt, "Future Plan") {
		t.Fatalf("expected Add Phone wizard & Android future notice: %q", tt.Texts())
	}
	if err := tt.Click("Generate QR"); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		ta.sync()
		if ta.add.qrBitmap != nil {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	tt.Frame()
	if ta.add.qrBitmap == nil || !hasText(tt, "https://relay.example.com/enroll?org=ACME") {
		t.Fatalf("expected generated QR bitmap & invite URL, got url=%q", ta.add.inviteURL)
	}
}

func TestUIActivityAndExport(t *testing.T) {
	expDir := t.TempDir()
	ta := newTestHarness(t, Options{
		StartPage: "activity",
		ExportDir: expDir,
	})
	sess, _ := triggerFakePaymentApproval(t, ta.gw)
	sess.Release(context.Background(), "", "done", "Completed")
	ta.sync()
	ta.act.dirty = true

	tt := mg.NewTester(ta.view, 1280, 820)
	if !hasText(tt, "Buy shipping label") {
		t.Fatalf("expected task in Activity view, got %q", tt.Texts())
	}
	if err := tt.Click("Export HTML / JSON"); err != nil {
		t.Fatal(err)
	}
	tt.Frame()
	if ta.act.lastExport == "" {
		t.Fatal("expected HTML export file path populated")
	}
	if _, err := os.Stat(ta.act.lastExport); err != nil {
		t.Fatalf("expected exported HTML file at %s: %v", ta.act.lastExport, err)
	}
}

func TestUISettingsPolicyAndAgentConnect(t *testing.T) {
	home := t.TempDir()
	data := t.TempDir()
	setup := &agents.Setup{
		Env: agents.Env{
			Home:       home,
			Executable: "/tmp/loopctrl-desktop",
			DataDir:    data,
			LookPath:   func(string) (string, error) { return "/usr/local/bin/claude", nil },
		},
	}
	ta := newTestHarness(t, Options{
		StartPage:  "settings",
		AgentSetup: setup,
	})
	ta.sync()

	tt := mg.NewTester(ta.view, 1280, 820)
	if err := tt.Click("Every action"); err != nil {
		t.Fatal(err)
	}
	if ta.gw.PolicyPreset() != policy.PresetEveryAction {
		t.Fatalf("expected policy updated to every_action, got %s", ta.gw.PolicyPreset())
	}

	if err := tt.Click("Connect Claude Code"); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(home, ".claude.json")); err != nil {
		t.Fatalf("expected .claude.json written on Connect click: %v", err)
	}
}
