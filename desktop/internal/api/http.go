// Package api provides the loopback-only Control HTTP API used by CY-Horizon's
// Sidecar supervisor, CLI subcommands, and external approval bridges.
// It is intentionally separate from the MCP server so agents never reach
// approvals, TakeOver, StopAll, or Relay enrollment endpoints.
package api

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/approval"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver/loopctrl"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/history"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/policy"
)

// Options configure the Control API HTTP handler.
type Options struct {
	Gateway *gateway.Gateway
	Relay   *loopctrl.RelayClient
	OpKeyID string
	OpName  string
	Token   string
}

// Handler serves the Control REST API.
type Handler struct {
	gw      *gateway.Gateway
	relay   *loopctrl.RelayClient
	opKeyID string
	opName  string
	token   string
}

// NewHandler creates a Control API handler.
func NewHandler(opts Options) *Handler {
	name := opts.OpName
	if name == "" {
		name = "LoopCtrl Desktop"
	}
	return &Handler{
		gw:      opts.Gateway,
		relay:   opts.Relay,
		opKeyID: opts.OpKeyID,
		opName:  name,
		token:   opts.Token,
	}
}

func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path == "/health" && r.Method == http.MethodGet {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		return
	}
	if r.Header.Get("Origin") != "" || !isLoopbackHost(r.Host) {
		writeErr(w, http.StatusForbidden, "forbidden")
		return
	}
	if !h.authorized(r) {
		writeErr(w, http.StatusUnauthorized, "unauthorized")
		return
	}

	path := r.URL.Path
	switch {
	case r.Method == http.MethodGet && path == "/api/v1/devices":
		writeJSON(w, http.StatusOK, map[string]any{"devices": h.gw.Devices()})
	case r.Method == http.MethodGet && strings.HasPrefix(path, "/api/v1/devices/") && strings.HasSuffix(path, "/audio"):
		h.handleAudio(w, r, strings.TrimSuffix(strings.TrimPrefix(path, "/api/v1/devices/"), "/audio"), false)
	case r.Method == http.MethodPost && strings.HasPrefix(path, "/api/v1/devices/") && strings.HasSuffix(path, "/audio"):
		h.handleAudio(w, r, strings.TrimSuffix(strings.TrimPrefix(path, "/api/v1/devices/"), "/audio"), true)
	case r.Method == http.MethodGet && path == "/api/v1/tasks":
		writeJSON(w, http.StatusOK, map[string]any{"tasks": h.gw.Tasks()})
	case r.Method == http.MethodGet && path == "/api/v1/needs":
		writeJSON(w, http.StatusOK, map[string]any{"needs": h.gw.Needs()})
	case r.Method == http.MethodPost && path == "/api/v1/stop-all":
		_ = h.gw.StopAll()
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
	case r.Method == http.MethodPost && path == "/api/v1/endpoints":
		h.handleAddEndpoint(w, r)
	case r.Method == http.MethodPost && path == "/api/v1/wifi":
		h.handleWiFi(w, r, "")
	case r.Method == http.MethodPost && strings.HasPrefix(path, "/api/v1/devices/") && strings.HasSuffix(path, "/wifi"):
		h.handleWiFi(w, r, strings.TrimSuffix(strings.TrimPrefix(path, "/api/v1/devices/"), "/wifi"))
	case r.Method == http.MethodGet && path == "/api/v1/relay/devices":
		h.handleRelayDevices(w, r)
	case r.Method == http.MethodPost && path == "/api/v1/relay/enroll":
		h.handleRelayEnroll(w, r)
	case r.Method == http.MethodGet && path == "/api/v1/history":
		h.handleHistoryList(w, r)
	case r.Method == http.MethodPost && path == "/api/v1/history/export":
		h.handleHistoryExport(w, r)
	case r.Method == http.MethodGet && strings.HasPrefix(path, "/api/v1/history/"):
		h.handleHistoryDetail(w, strings.TrimPrefix(path, "/api/v1/history/"))
	case r.Method == http.MethodGet && path == "/api/v1/settings":
		h.handleGetSettings(w)
	case r.Method == http.MethodPost && path == "/api/v1/settings":
		h.handleUpdateSettings(w, r)
	case r.Method == http.MethodPost && strings.HasPrefix(path, "/api/v1/needs/") && strings.HasSuffix(path, "/decide"):
		needID := strings.TrimSuffix(strings.TrimPrefix(path, "/api/v1/needs/"), "/decide")
		h.handleDecide(w, r, needID)
	case r.Method == http.MethodPost && strings.HasPrefix(path, "/api/v1/devices/"):
		h.handleDeviceAction(w, r, strings.TrimPrefix(path, "/api/v1/devices/"))
	default:
		writeErr(w, http.StatusNotFound, "not found")
	}
}

func (h *Handler) handleWiFi(w http.ResponseWriter, r *http.Request, deviceID string) {
	var body struct {
		Enabled *bool `json:"enabled"`
		Use     bool  `json:"use_over_wifi"`
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, err.Error())
		return
	}
	var err error
	if body.Enabled != nil {
		err = h.gw.SetWiFi(*body.Enabled)
	}
	if err == nil && (body.Use || deviceID != "") {
		if deviceID == "" {
			writeErr(w, http.StatusBadRequest, "device id is required for use_over_wifi")
			return
		}
		err = h.gw.UseOverWiFi(deviceID)
	}
	if err != nil {
		status := http.StatusNotImplemented
		if !errors.Is(err, driver.ErrUnsupported) {
			status = http.StatusBadRequest
		}
		writeErr(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (h *Handler) handleAudio(w http.ResponseWriter, r *http.Request, deviceID string, update bool) {
	if deviceID == "" {
		writeErr(w, http.StatusNotFound, "device id is required")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 15*time.Second)
	defer cancel()
	if !update {
		info, err := h.gw.Audio(ctx, deviceID)
		if err != nil {
			writeErr(w, http.StatusNotFound, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, info)
		return
	}
	var body struct {
		Mode string `json:"mode"`
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, err.Error())
		return
	}
	mode := driver.AudioMode(body.Mode)
	if mode != driver.AudioOff && mode != driver.AudioBoth && mode != driver.AudioComputer && mode != driver.AudioMirror && mode != driver.AudioPhoneMuted {
		writeErr(w, http.StatusBadRequest, "mode must be off, both, or computer")
		return
	}
	info, err := h.gw.SetAudioMode(ctx, deviceID, mode)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, driver.ErrUnsupported) {
			status = http.StatusNotImplemented
		}
		writeErr(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, info)
}

func (h *Handler) handleDecide(w http.ResponseWriter, r *http.Request, needID string) {
	var body struct {
		Decision string `json:"decision"` // "allow_once" | "allow_for_task" | "deny"
		Note     string `json:"note"`
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, err.Error())
		return
	}
	d := approval.Decision(body.Decision)
	switch d {
	case approval.DecisionAllowOnce, approval.DecisionAllowForTask, approval.DecisionDeny:
	default:
		writeErr(w, http.StatusBadRequest, "decision must be allow_once, allow_for_task, or deny")
		return
	}
	if err := h.gw.Decide(needID, d, body.Note); err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, approval.ErrNotFound) {
			status = http.StatusNotFound
		} else if errors.Is(err, approval.ErrNotOpen) {
			status = http.StatusConflict
		}
		writeErr(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (h *Handler) handleDeviceAction(w http.ResponseWriter, r *http.Request, rest string) {
	parts := strings.Split(rest, "/")
	if len(parts) != 2 || parts[0] == "" {
		writeErr(w, http.StatusNotFound, "invalid device route")
		return
	}
	devID, action := parts[0], parts[1]
	switch action {
	case "takeover":
		if err := h.gw.TakeOver(devID); err != nil {
			writeErr(w, http.StatusNotFound, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
	case "handback":
		var body struct {
			Note string `json:"note"`
		}
		_ = readJSON(r, &body)
		if err := h.gw.HandBack(devID, body.Note); err != nil {
			writeErr(w, http.StatusNotFound, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
	case "stop":
		if err := h.gw.Stop(devID); err != nil {
			writeErr(w, http.StatusNotFound, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
	default:
		writeErr(w, http.StatusNotFound, "unknown device action")
	}
}

func (h *Handler) handleAddEndpoint(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Endpoint string `json:"endpoint"`
	}
	if err := readJSON(r, &body); err != nil || strings.TrimSpace(body.Endpoint) == "" {
		writeErr(w, http.StatusBadRequest, "endpoint is required")
		return
	}
	if err := h.gw.AddEndpoint(body.Endpoint); err != nil {
		writeErr(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "devices": h.gw.Devices()})
}

func (h *Handler) handleRelayDevices(w http.ResponseWriter, r *http.Request) {
	if h.relay == nil {
		writeErr(w, http.StatusServiceUnavailable, "relay not configured")
		return
	}
	devs, err := h.relay.ListDevices(r.Context())
	if err != nil {
		writeErr(w, http.StatusBadGateway, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"devices": devs})
}

func (h *Handler) handleRelayEnroll(w http.ResponseWriter, r *http.Request) {
	if h.relay == nil {
		writeErr(w, http.StatusServiceUnavailable, "relay not configured")
		return
	}
	var body struct {
		Organization string `json:"organization"`
		ExpiresIn    int    `json:"expires_in"`
	}
	_ = readJSON(r, &body)

	var ops []loopctrl.RelayOperator
	if h.opKeyID != "" {
		ops = append(ops, loopctrl.RelayOperator{Name: h.opName, KeyID: h.opKeyID})
	}
	resp, err := h.relay.CreateEnrollment(r.Context(), loopctrl.EnrollmentRequest{
		Operators:    ops,
		Organization: body.Organization,
		ExpiresIn:    body.ExpiresIn,
	})
	if err != nil {
		writeErr(w, http.StatusBadGateway, err.Error())
		return
	}
	writeJSON(w, http.StatusCreated, resp)
}

func (h *Handler) handleHistoryList(w http.ResponseWriter, r *http.Request) {
	st := h.gw.History()
	if st == nil {
		writeJSON(w, http.StatusOK, map[string]any{"tasks": []history.TaskRecord{}})
		return
	}
	limit := 50
	if raw := r.URL.Query().Get("limit"); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 && n <= 500 {
			limit = n
		}
	}
	tasks, err := st.ListTasks(limit)
	if err != nil {
		writeErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"tasks": tasks})
}

func (h *Handler) handleHistoryDetail(w http.ResponseWriter, taskID string) {
	st := h.gw.History()
	if st == nil {
		writeErr(w, http.StatusNotFound, "history not enabled")
		return
	}
	detail, err := st.GetTask(taskID)
	if err != nil {
		if errors.Is(err, history.ErrNotFound) {
			writeErr(w, http.StatusNotFound, "task not found")
			return
		}
		writeErr(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, detail)
}

func (h *Handler) handleHistoryExport(w http.ResponseWriter, r *http.Request) {
	st := h.gw.History()
	if st == nil {
		writeErr(w, http.StatusServiceUnavailable, "history not enabled")
		return
	}
	var body struct {
		TaskID string `json:"task_id"`
		OutDir string `json:"out_dir"`
		Limit  int    `json:"limit"`
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, err.Error())
		return
	}
	var res history.ExportResult
	var err error
	if body.TaskID != "" {
		res, err = st.ExportTask(body.TaskID, body.OutDir)
	} else {
		limit := body.Limit
		if limit <= 0 {
			limit = 50
		}
		res, err = st.ExportRecent(body.OutDir, limit)
	}
	if err != nil {
		status := http.StatusInternalServerError
		if errors.Is(err, history.ErrNotFound) {
			status = http.StatusNotFound
		}
		writeErr(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (h *Handler) handleGetSettings(w http.ResponseWriter) {
	writeJSON(w, http.StatusOK, map[string]any{
		"policy_preset":     string(h.gw.PolicyPreset()),
		"global_read_only":  h.gw.GlobalReadOnly(),
		"recording_enabled": h.gw.RecordingEnabled(),
	})
}

func (h *Handler) handleUpdateSettings(w http.ResponseWriter, r *http.Request) {
	var body struct {
		PolicyPreset     *string `json:"policy_preset"`
		GlobalReadOnly   *bool   `json:"global_read_only"`
		RecordingEnabled *bool   `json:"recording_enabled"`
	}
	if err := readJSON(r, &body); err != nil {
		writeErr(w, http.StatusBadRequest, err.Error())
		return
	}
	if body.PolicyPreset != nil {
		switch policy.Preset(*body.PolicyPreset) {
		case policy.PresetPaymentsOnly, policy.PresetPaymentsMessagesDeletions, policy.PresetEveryAction:
			h.gw.SetPolicyPreset(policy.Preset(*body.PolicyPreset))
		default:
			writeErr(w, http.StatusBadRequest, "invalid policy_preset")
			return
		}
	}
	if body.GlobalReadOnly != nil {
		h.gw.SetGlobalReadOnly(*body.GlobalReadOnly)
	}
	if body.RecordingEnabled != nil {
		h.gw.SetRecordingEnabled(*body.RecordingEnabled)
	}
	h.handleGetSettings(w)
}

func (h *Handler) authorized(r *http.Request) bool {
	if h.token == "" {
		return true
	}
	auth := r.Header.Get("Authorization")
	const prefix = "Bearer "
	if !strings.HasPrefix(auth, prefix) {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(auth[len(prefix):]), []byte(h.token)) == 1
}

func isLoopbackHost(rawHost string) bool {
	if rawHost == "" {
		return false
	}
	host := rawHost
	if hPart, _, err := net.SplitHostPort(rawHost); err == nil {
		host = hPart
	}
	host = strings.ToLower(strings.Trim(host, "[]"))
	if host == "localhost" {
		return true
	}
	addr, err := netip.ParseAddr(host)
	return err == nil && addr.IsLoopback()
}

func readJSON(r *http.Request, dst any) error {
	raw, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	if err != nil {
		return err
	}
	if len(strings.TrimSpace(string(raw))) == 0 {
		return nil
	}
	return json.Unmarshal(raw, dst)
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]any{"ok": false, "error": msg})
}
