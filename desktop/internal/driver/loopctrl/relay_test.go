package loopctrl

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestRelayClientAdminEndpoints(t *testing.T) {
	mux := http.NewServeMux()
	mux.HandleFunc("/v1/admin/devices", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer op-secret" {
			http.Error(w, "unauthorized", 401)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"devices": []RelayDevice{
				{
					DeviceID:  "dev_1",
					Name:      "Overseas Phone 1",
					PublicURL: "https://abc1.relay.example.com",
					Online:    true,
				},
			},
		})
	})
	mux.HandleFunc("/v1/admin/enrollments", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "method", 405)
			return
		}
		w.WriteHeader(http.StatusCreated)
		_ = json.NewEncoder(w).Encode(EnrollmentResponse{
			Code:        "ABCD1234",
			DisplayCode: "ABCD-1234",
			Invite:      "loopctrl://connect?v=1&server=relay.example.com&code=ABCD1234",
		})
	})
	mux.HandleFunc("/v1/devices/dev_1", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodDelete {
			http.Error(w, "method", 405)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	})

	srv := httptest.NewServer(mux)
	defer srv.Close()

	rc := NewRelayClient(RelayConfig{
		BaseURL:       srv.URL,
		OperatorToken: "op-secret",
		HTTPClient:    srv.Client(),
	})
	ctx := context.Background()

	devs, err := rc.ListDevices(ctx)
	if err != nil || len(devs) != 1 || devs[0].DeviceID != "dev_1" {
		t.Fatalf("ListDevices failed: devs=%+v err=%v", devs, err)
	}
	enr, err := rc.CreateEnrollment(ctx, EnrollmentRequest{
		Operators: []RelayOperator{{Name: "Desk", KeyID: "001122"}},
	})
	if err != nil || enr.Code != "ABCD1234" {
		t.Fatalf("CreateEnrollment failed: enr=%+v err=%v", enr, err)
	}
	if err := rc.UnbindDevice(ctx, "dev_1"); err != nil {
		t.Fatalf("UnbindDevice failed: %v", err)
	}
}
