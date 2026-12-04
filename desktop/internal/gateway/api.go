package gateway

import (
	"context"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/approval"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/history"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/policy"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

// API defines the client-facing control surface used by the desktop UI,
// local Control HTTP API, and WebMirror. MCP agents never call these methods.
type API interface {
	Devices() []DeviceView
	Tasks() []TaskView
	Needs() []NeedView
	Subscribe(ctx context.Context) <-chan Event

	Decide(needID string, d approval.Decision, note string) error
	TakeOver(deviceID string) error
	HandBack(deviceID, note string) error
	Stop(deviceID string) error
	StopAll() error

	Stream(ctx context.Context, deviceID string, opt driver.StreamOptions) (driver.Stream, error)
	Audio(ctx context.Context, deviceID string) (AudioInfo, error)
	SetAudioMode(ctx context.Context, deviceID string, mode driver.AudioMode) (AudioInfo, error)
	OpenAudio(ctx context.Context, deviceID string) (driver.AudioStream, error)
	SetWiFi(on bool) error
	UseOverWiFi(deviceID string) error
	Screenshot(ctx context.Context, deviceID string) ([]byte, string, error)
	Touch(deviceID string, a driver.TouchAction, p screen.Point) error
	Key(deviceID string, k driver.Key) error
	Text(deviceID string, text string) error
	AddEndpoint(endpoint string) error

	History() *history.Store
	PolicyPreset() policy.Preset
	SetPolicyPreset(p policy.Preset)
	GlobalReadOnly() bool
	SetGlobalReadOnly(on bool)
	RecordingEnabled() bool
	SetRecordingEnabled(on bool)
}

type AudioInfo struct {
	Mode        driver.AudioMode `json:"mode"`
	CanBoth     bool             `json:"can_both"`
	CanComputer bool             `json:"can_computer"`
	Backend     string           `json:"backend"`
	Platform    driver.Platform  `json:"platform"`
	Reason      string           `json:"reason,omitempty"`
	Warnings    []string         `json:"warnings,omitempty"`
	Status      string           `json:"status"`
	SampleRate  int              `json:"sample_rate"`
	Channels    int              `json:"channels"`
	Bits        int              `json:"bits"`
}

// DeviceStatus ranks device attention state for UI and monitoring.
type DeviceStatus string

const (
	DeviceNeedsYou   DeviceStatus = "needs_you"
	DeviceNeedsSetup DeviceStatus = "needs_setup"
	DeviceLocked     DeviceStatus = "locked"
	DeviceInControl  DeviceStatus = "in_control"
	DeviceWorking    DeviceStatus = "working"
	DeviceIdle       DeviceStatus = "idle"
	DeviceOffline    DeviceStatus = "offline"
)

// DeviceView summarizes one device in the gateway pool.
type DeviceView struct {
	Info       driver.Info  `json:"info"`
	Status     DeviceStatus `json:"status"`
	StatusLine string       `json:"status_line"`
	TaskID     string       `json:"task_id,omitempty"`
	AgentName  string       `json:"agent_name,omitempty"`
	LeaseGen   uint64       `json:"lease_gen"`
	LeaseEnded time.Time    `json:"lease_ended,omitzero"`
	Streaming  bool         `json:"streaming"`
	Paused     bool         `json:"paused"`
}

// TaskView summarizes an active or recently ended agent task.
type TaskView struct {
	ID        string    `json:"id"`
	DeviceID  string    `json:"device_id"`
	AgentName string    `json:"agent_name"`
	Name      string    `json:"name"`
	Status    string    `json:"status"` // "running" | "paused" | "done" | "failed" | "stopped"
	Steps     int       `json:"steps"`
	StartedAt time.Time `json:"started_at"`
	EndedAt   time.Time `json:"ended_at,omitzero"`
}

// NeedKind classifies items waiting for human input.
type NeedKind string

const (
	NeedApproval NeedKind = "approval"
	NeedSetup    NeedKind = "setup"
	NeedUnlock   NeedKind = "unlock"
)

// NeedView represents a card in the "Needs you" / CY-Horizon 等你区 queue.
type NeedView struct {
	ID          string            `json:"id"`
	Kind        NeedKind          `json:"kind"`
	DeviceID    string            `json:"device_id"`
	DeviceName  string            `json:"device_name"`
	AgentName   string            `json:"agent_name,omitempty"`
	TaskName    string            `json:"task_name,omitempty"`
	Rule        string            `json:"rule,omitempty"`
	Summary     string            `json:"summary"`
	TargetLabel string            `json:"target_label,omitempty"`
	Screenshot  []byte            `json:"screenshot_jpeg,omitempty"`
	Approval    *approval.Request `json:"approval,omitempty"`
	CreatedAt   time.Time         `json:"created_at"`
	ExpiresAt   time.Time         `json:"expires_at,omitzero"`
}

// Event is a notification emitted by the gateway to local subscribers and webhooks.
type Event struct {
	Type     string    `json:"type"`
	DeviceID string    `json:"device_id,omitempty"`
	TaskID   string    `json:"task_id,omitempty"`
	Detail   string    `json:"detail,omitempty"`
	Data     any       `json:"data,omitempty"`
	At       time.Time `json:"at"`
}
