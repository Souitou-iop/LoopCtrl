package loopctrl

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

// RelayConfig configures a connection to a self-hosted LoopCtrl Relay (server/connect/relay).
type RelayConfig struct {
	BaseURL              string
	OperatorToken        string
	CFAccessClientID     string
	CFAccessClientSecret string
	HTTPClient           *http.Client
}

// RelayDevice represents one enrolled phone reported by GET /v1/admin/devices.
type RelayDevice struct {
	DeviceID     string          `json:"device_id"`
	Name         string          `json:"name"`
	Organization string          `json:"organization"`
	PublicURL    string          `json:"public_url"`
	Online       bool            `json:"online"`
	Streams      int             `json:"streams"`
	Operators    []RelayOperator `json:"operators,omitempty"`
}

// RelayOperator describes a pre-authorized operator on a Relay invite.
type RelayOperator struct {
	Name  string `json:"name"`
	KeyID string `json:"key_id"`
}

// EnrollmentRequest creates a one-time loopctrl://connect invite on the Relay.
type EnrollmentRequest struct {
	Operators    []RelayOperator `json:"operators"`
	Organization string          `json:"organization,omitempty"`
	Capabilities []string        `json:"capabilities,omitempty"`
	ExpiresIn    int             `json:"expires_in,omitempty"`
}

// EnrollmentResponse is returned by POST /v1/admin/enrollments.
type EnrollmentResponse struct {
	Code        string `json:"code"`
	DisplayCode string `json:"display_code"`
	ExpiresAt   int64  `json:"expires_at"`
	Server      string `json:"server"`
	Invite      string `json:"invite"`
}

// RelayClient manages phones enrolled on a LoopCtrl Relay server.
type RelayClient struct {
	baseURL              string
	relayOrigin          string
	operatorToken        string
	cfAccessClientID     string
	cfAccessClientSecret string
	http                 *http.Client
}

// NewRelayClient builds a RelayClient.
func NewRelayClient(cfg RelayConfig) *RelayClient {
	hc := cfg.HTTPClient
	if hc == nil {
		hc = &http.Client{Timeout: 20 * time.Second}
	}
	base := strings.TrimRight(strings.TrimSpace(cfg.BaseURL), "/")
	return &RelayClient{
		baseURL:              base,
		relayOrigin:          normalizeOrigin(base),
		operatorToken:        strings.TrimSpace(cfg.OperatorToken),
		cfAccessClientID:     strings.TrimSpace(cfg.CFAccessClientID),
		cfAccessClientSecret: strings.TrimSpace(cfg.CFAccessClientSecret),
		http:                 hc,
	}
}

// BaseURL returns the configured Relay base URL.
func (r *RelayClient) BaseURL() string { return r.baseURL }

// Origin returns the normalized https host:port origin if HTTPS, else empty.
func (r *RelayClient) Origin() string { return r.relayOrigin }

func (r *RelayClient) do(ctx context.Context, method, path string, body any) (int, []byte, error) {
	if r.baseURL == "" {
		return 0, nil, errors.New("relay base URL not configured")
	}
	var reader io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return 0, nil, err
		}
		reader = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, r.baseURL+path, reader)
	if err != nil {
		return 0, nil, err
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if r.operatorToken != "" {
		req.Header.Set("Authorization", "Bearer "+r.operatorToken)
	}
	if r.cfAccessClientID != "" && r.cfAccessClientSecret != "" && req.URL.Scheme == "https" {
		req.Header.Set("CF-Access-Client-Id", r.cfAccessClientID)
		req.Header.Set("CF-Access-Client-Secret", r.cfAccessClientSecret)
	}
	resp, err := r.http.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	return resp.StatusCode, raw, err
}

// ListDevices queries GET /v1/admin/devices.
func (r *RelayClient) ListDevices(ctx context.Context) ([]RelayDevice, error) {
	status, raw, err := r.do(ctx, http.MethodGet, "/v1/admin/devices", nil)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("relay list devices HTTP %d: %s", status, strings.TrimSpace(string(raw)))
	}
	var out struct {
		Devices []RelayDevice `json:"devices"`
	}
	if err := json.Unmarshal(raw, &out); err != nil {
		return nil, err
	}
	return out.Devices, nil
}

// CreateEnrollment calls POST /v1/admin/enrollments to mint an invite code/link.
func (r *RelayClient) CreateEnrollment(ctx context.Context, req EnrollmentRequest) (EnrollmentResponse, error) {
	if req.ExpiresIn <= 0 {
		req.ExpiresIn = 600
	}
	status, raw, err := r.do(ctx, http.MethodPost, "/v1/admin/enrollments", req)
	if err != nil {
		return EnrollmentResponse{}, err
	}
	if status != http.StatusCreated && status != http.StatusOK {
		return EnrollmentResponse{}, fmt.Errorf("relay enrollment HTTP %d: %s", status, strings.TrimSpace(string(raw)))
	}
	var out EnrollmentResponse
	if err := json.Unmarshal(raw, &out); err != nil {
		return EnrollmentResponse{}, err
	}
	return out, nil
}

// UnbindDevice removes a device binding via DELETE /v1/devices/{id}.
func (r *RelayClient) UnbindDevice(ctx context.Context, deviceID string) error {
	status, raw, err := r.do(ctx, http.MethodDelete, "/v1/devices/"+deviceID, nil)
	if err != nil {
		return err
	}
	if status != http.StatusOK && status != http.StatusNoContent {
		return fmt.Errorf("relay unbind HTTP %d: %s", status, strings.TrimSpace(string(raw)))
	}
	return nil
}
