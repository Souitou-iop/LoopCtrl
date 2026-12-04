package gateway

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"sync/atomic"
	"testing"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/approval"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver/fake"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/history"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/policy"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

func TestGatewayLeasePolicyApprovalTakeOverAndWebhook(t *testing.T) {
	var webhookHits atomic.Int32
	var validEnvelopes atomic.Int32
	whSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") == "Bearer wh-tok" {
			webhookHits.Add(1)
			var env struct {
				Kind    string `json:"kind"`
				Payload Event  `json:"payload"`
			}
			if err := json.NewDecoder(r.Body).Decode(&env); err == nil && env.Kind != "" && env.Payload.Type == env.Kind {
				validEnvelopes.Add(1)
			}
		}
		w.WriteHeader(200)
	}))
	defer whSrv.Close()

	g := New(Options{
		Providers:    []driver.Provider{fake.NewProvider()},
		Policy:       policy.DefaultEngine(policy.PresetPaymentsOnly),
		ApprovalMode: approval.ModeLocal,
		ApprovalTTL:  2 * time.Second,
		ApprovalWait: 60 * time.Millisecond,
		Webhook:      WebhookConfig{URL: whSrv.URL, Token: "wh-tok"},
	})
	defer g.Close()

	ctx := context.Background()
	s1 := g.OpenSession("Claude Code", false)
	defer s1.Close()

	res := s1.Connect(ctx, ConnectRequest{Task: "Trade checkout"})
	if res.Status != StatusSettled {
		t.Fatalf("Connect failed: %+v", res)
	}

	// Second session must receive lease_held.
	s2 := g.OpenSession("Codex", false)
	defer s2.Close()
	if r2 := s2.Connect(ctx, ConnectRequest{Task: "Competing"}); r2.ErrorCode != "lease_held" {
		t.Fatalf("expected lease_held, got %+v", r2)
	}

	// Launch TradeShop -> Tap Pay -> triggers approval_pending -> Decide allow -> retry settles.
	if r := s1.Launch(ctx, "", "TradeShop", "", ""); r.Status != StatusSettled {
		t.Fatalf("Launch TradeShop failed: %+v", r)
	}
	obs := s1.Observe(ctx, "", false)
	if obs.Status != StatusSettled {
		t.Fatalf("Observe failed: %+v", obs)
	}

	// Coordinate tap directly on Pay $12.80 must still trigger payment approval!
	payRes := s1.Tap(ctx, TapParams{X: 200, Y: 760, HasCoords: true, Intent: "Pay $12.80"})
	if payRes.Status != StatusApprovalPending || payRes.ApprovalID == "" {
		t.Fatalf("expected approval_pending on Pay coord tap, got %+v\nscreen:\n%s", payRes, obs.ScreenText)
	}

	if err := g.Decide(payRes.ApprovalID, approval.DecisionAllowOnce, "ok"); err != nil {
		t.Fatalf("Decide failed: %v", err)
	}
	paid := s1.Tap(ctx, TapParams{X: 200, Y: 760, HasCoords: true, Intent: "Pay $12.80", ApprovalID: payRes.ApprovalID})
	if paid.Status != StatusSettled {
		t.Fatalf("expected settled after approval, got %+v", paid)
	}

	// Person Touch triggers TakeOver -> agent gets user_took_over then paused -> HandBack resumes.
	if err := g.Touch("fake-iphone-17", driver.TouchDown, screen.Point{X: 100, Y: 200}); err != nil {
		t.Fatalf("Touch failed: %v", err)
	}
	if r := s1.Observe(ctx, "", false); r.Status != StatusUserTookOver {
		t.Fatalf("expected user_took_over, got %+v", r)
	}
	if r := s1.Observe(ctx, "", false); r.Status != StatusPaused {
		t.Fatalf("expected paused on second call, got %+v", r)
	}
	if err := g.HandBack("fake-iphone-17", "done"); err != nil {
		t.Fatalf("HandBack failed: %v", err)
	}
	if r := s1.Observe(ctx, "", false); r.Status != StatusSettled {
		t.Fatalf("expected settled after HandBack, got %+v", r)
	}

	// StreamHub fan-out to 2 viewers.
	st1, err := g.Stream(ctx, "fake-iphone-17", driver.StreamOptions{})
	if err != nil {
		t.Fatal(err)
	}
	defer st1.Close()
	st2, err := g.Stream(ctx, "fake-iphone-17", driver.StreamOptions{})
	if err != nil {
		t.Fatal(err)
	}
	defer st2.Close()

	select {
	case ev := <-st2.Events():
		if ev.Config == nil && ev.Frame == nil && ev.State == nil {
			t.Fatalf("unexpected empty event: %+v", ev)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for hub event on second subscriber")
	}

	// Wait briefly for async webhook events.
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) && webhookHits.Load() == 0 {
		time.Sleep(15 * time.Millisecond)
	}
	if webhookHits.Load() == 0 {
		t.Fatal("expected webhook events to be delivered")
	}
	if validEnvelopes.Load() == 0 {
		t.Fatal("expected webhook events wrapped in {kind, payload} envelope")
	}
}

func TestStreamHubDetectsRemoteWebTakeOver(t *testing.T) {
	ch := make(chan driver.StreamEvent, 4)
	mockStream := &chanStream{ch: ch}
	var tookOver atomic.Bool

	hub := newStreamHub(
		"dev-1",
		func(_ context.Context, _ driver.StreamOptions) (driver.Stream, error) { return mockStream, nil },
		func(string) { tookOver.Store(true) },
		nil,
	)
	defer hub.Close()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	sub, err := hub.Subscribe(ctx, driver.StreamOptions{})
	if err != nil {
		t.Fatal(err)
	}
	defer sub.Close()

	ch <- driver.StreamEvent{State: &driver.StreamState{HumanOperating: true}}
	<-sub.Events()
	if !tookOver.Load() {
		t.Fatal("expected HumanOperating stream state to trigger TakeOver")
	}
}

func TestGatewayHistoryRecordingAndSettings(t *testing.T) {
	st, err := history.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	g := New(Options{
		Providers:        []driver.Provider{fake.NewProvider()},
		Policy:           policy.DefaultEngine(policy.PresetPaymentsOnly),
		ApprovalMode:     approval.ModeExternal,
		ApprovalWait:     20 * time.Millisecond,
		History:          st,
		RecordingEnabled: true,
	})
	defer g.Close()

	if g.PolicyPreset() != policy.PresetPaymentsOnly {
		t.Fatalf("unexpected preset: %s", g.PolicyPreset())
	}
	g.SetPolicyPreset(policy.PresetPaymentsMessagesDeletions)
	if g.PolicyPreset() != policy.PresetPaymentsMessagesDeletions {
		t.Fatalf("preset did not update: %s", g.PolicyPreset())
	}

	ctx := context.Background()
	sess := g.OpenSession("CY-Horizon", false)
	res := sess.Connect(ctx, ConnectRequest{Task: "Record fake flow"})
	if res.Status != StatusSettled {
		t.Fatalf("Connect: %+v", res)
	}
	// Let fake stream emit at least one IDR frame for recorder.
	time.Sleep(150 * time.Millisecond)

	if r := sess.Launch(ctx, "", "TradeShop", "", ""); r.Status != StatusSettled {
		t.Fatalf("Launch: %+v", r)
	}
	// Blocked app (BankApp) must be denied and recorded safely.
	if b := sess.Launch(ctx, "", "BankApp", "", ""); b.Status != StatusBlockedByPolicy {
		t.Fatalf("expected blocked_by_policy, got %+v", b)
	}
	// Read-only global toggle blocks subsequent taps.
	g.SetGlobalReadOnly(true)
	if ro := sess.Tap(ctx, TapParams{X: 200, Y: 760, HasCoords: true}); ro.Status != StatusBlockedByPolicy || ro.Rule != "Read-only" {
		t.Fatalf("expected global Read-only deny, got %+v", ro)
	}

	sess.Release(ctx, "", "done", "Finished")
	sess.Close()

	tasks, err := st.ListTasks(10)
	if err != nil || len(tasks) != 1 {
		t.Fatalf("expected 1 persisted task, got len=%d err=%v", len(tasks), err)
	}
	detail, err := st.GetTask(tasks[0].ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(detail.Steps) < 2 {
		t.Fatalf("expected recorded steps, got %d", len(detail.Steps))
	}
	if detail.Recording == nil {
		t.Fatalf("expected fMP4 recording persisted for task")
	}
	if fi, err := os.Stat(detail.Recording.Path); err != nil || fi.Size() == 0 {
		t.Fatalf("expected non-empty mp4 file %s, err=%v", detail.Recording.Path, err)
	}
}

type chanStream struct{ ch chan driver.StreamEvent }

func (c *chanStream) Events() <-chan driver.StreamEvent       { return c.ch }
func (c *chanStream) RequestKeyFrame(_ context.Context) error { return nil }
func (c *chanStream) Close() error                            { close(c.ch); return nil }

var _ = json.Marshal
