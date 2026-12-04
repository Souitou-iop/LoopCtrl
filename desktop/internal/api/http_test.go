package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver/fake"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/history"
)

func TestControlAPIDevicesAndNeedsDecide(t *testing.T) {
	g := gateway.New(gateway.Options{
		Providers:    []driver.Provider{fake.NewProvider()},
		ApprovalWait: 40 * time.Millisecond,
	})
	defer g.Close()

	h := NewHandler(Options{
		Gateway: g,
		Token:   "admin-secret",
	})
	srv := httptest.NewServer(h)
	defer srv.Close()

	// Unauthenticated /api/v1/devices must return 401.
	rUnauth, err := http.Get(srv.URL + "/api/v1/devices")
	if err != nil {
		t.Fatal(err)
	}
	rUnauth.Body.Close()
	if rUnauth.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401, got %d", rUnauth.StatusCode)
	}

	// Trigger an approval in gateway, inspect /needs, decide via API.
	sess := g.OpenSession("CY-Horizon", false)
	defer sess.Close()
	ctx := context.Background()
	sess.Connect(ctx, gateway.ConnectRequest{Task: "Pay order"})
	sess.Launch(ctx, "", "TradeShop", "", "")
	tapRes := sess.Tap(ctx, gateway.TapParams{X: 200, Y: 760, HasCoords: true})
	if tapRes.Status != gateway.StatusApprovalPending {
		t.Fatalf("expected approval_pending, got %+v", tapRes)
	}

	reqNeeds, _ := http.NewRequest(http.MethodGet, srv.URL+"/api/v1/needs", nil)
	reqNeeds.Header.Set("Authorization", "Bearer admin-secret")
	respNeeds, err := srv.Client().Do(reqNeeds)
	if err != nil {
		t.Fatal(err)
	}
	var needsBody struct {
		Needs []gateway.NeedView `json:"needs"`
	}
	_ = json.NewDecoder(respNeeds.Body).Decode(&needsBody)
	respNeeds.Body.Close()
	if len(needsBody.Needs) != 1 || needsBody.Needs[0].ID != tapRes.ApprovalID {
		t.Fatalf("unexpected needs: %+v", needsBody.Needs)
	}

	reqDecide, _ := http.NewRequest(http.MethodPost, srv.URL+"/api/v1/needs/"+tapRes.ApprovalID+"/decide",
		strings.NewReader(`{"decision":"allow_once","note":"approved from api"}`))
	reqDecide.Header.Set("Authorization", "Bearer admin-secret")
	respDecide, err := srv.Client().Do(reqDecide)
	if err != nil {
		t.Fatal(err)
	}
	respDecide.Body.Close()
	if respDecide.StatusCode != http.StatusOK {
		t.Fatalf("decide failed status=%d", respDecide.StatusCode)
	}

	paid := sess.Tap(ctx, gateway.TapParams{X: 200, Y: 760, HasCoords: true, ApprovalID: tapRes.ApprovalID})
	if paid.Status != gateway.StatusSettled {
		t.Fatalf("expected settled after API decide, got %+v", paid)
	}
}

func TestControlAPIHistoryAndSettings(t *testing.T) {
	st, err := history.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	g := gateway.New(gateway.Options{
		Providers: []driver.Provider{fake.NewProvider()},
		History:   st,
	})
	defer g.Close()

	h := NewHandler(Options{Gateway: g, Token: "admin-secret"})
	srv := httptest.NewServer(h)
	defer srv.Close()

	sess := g.OpenSession("TestAgent", false)
	ctx := context.Background()
	sess.Connect(ctx, gateway.ConnectRequest{Task: "API history test"})
	sess.Launch(ctx, "", "TradeShop", "", "")
	sess.Release(ctx, "", "done", "ok")
	sess.Close()

	// Check /api/v1/history
	reqHist, _ := http.NewRequest(http.MethodGet, srv.URL+"/api/v1/history", nil)
	reqHist.Header.Set("Authorization", "Bearer admin-secret")
	respHist, err := srv.Client().Do(reqHist)
	if err != nil {
		t.Fatal(err)
	}
	var histBody struct {
		Tasks []history.TaskRecord `json:"tasks"`
	}
	_ = json.NewDecoder(respHist.Body).Decode(&histBody)
	respHist.Body.Close()
	if len(histBody.Tasks) != 1 {
		t.Fatalf("expected 1 history task, got %+v", histBody.Tasks)
	}

	// Export task via API
	expOut := t.TempDir()
	reqExp, _ := http.NewRequest(http.MethodPost, srv.URL+"/api/v1/history/export",
		strings.NewReader(`{"task_id":"`+histBody.Tasks[0].ID+`","out_dir":"`+strings.ReplaceAll(expOut, `\`, `\\`)+`"}`))
	reqExp.Header.Set("Authorization", "Bearer admin-secret")
	respExp, err := srv.Client().Do(reqExp)
	if err != nil {
		t.Fatal(err)
	}
	var expBody history.ExportResult
	_ = json.NewDecoder(respExp.Body).Decode(&expBody)
	respExp.Body.Close()
	if expBody.HTMLPath == "" || expBody.JSONPath == "" {
		t.Fatalf("expected export paths, got %+v", expBody)
	}

	// Update settings via API
	reqSet, _ := http.NewRequest(http.MethodPost, srv.URL+"/api/v1/settings",
		strings.NewReader(`{"policy_preset":"every_action","global_read_only":true,"recording_enabled":true}`))
	reqSet.Header.Set("Authorization", "Bearer admin-secret")
	respSet, err := srv.Client().Do(reqSet)
	if err != nil {
		t.Fatal(err)
	}
	var setBody struct {
		PolicyPreset     string `json:"policy_preset"`
		GlobalReadOnly   bool   `json:"global_read_only"`
		RecordingEnabled bool   `json:"recording_enabled"`
	}
	_ = json.NewDecoder(respSet.Body).Decode(&setBody)
	respSet.Body.Close()
	if setBody.PolicyPreset != "every_action" || !setBody.GlobalReadOnly || !setBody.RecordingEnabled {
		t.Fatalf("unexpected settings: %+v", setBody)
	}
}
