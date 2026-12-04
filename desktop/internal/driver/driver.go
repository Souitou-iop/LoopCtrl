// Package driver defines the platform-agnostic contracts for controlling
// mobile devices. The gateway, policy engine, MCP server, and UI talk only to
// these interfaces so iOS (LoopCtrl), simulated devices (fake), and future
// Android drivers share the exact same control plane.
package driver

import (
	"context"
	"errors"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

// Platform identifies a phone OS.
type Platform string

const (
	PlatformIOS     Platform = "ios"
	PlatformAndroid Platform = "android" // Reserved for future support plan (adb + scrcpy)
)

// TransportKind describes how the desktop reaches the device.
type TransportKind string

const (
	TransportUSB     TransportKind = "usb"
	TransportWiFi    TransportKind = "wifi"
	TransportLAN     TransportKind = "lan"
	TransportTailnet TransportKind = "tailnet"
	TransportRelay   TransportKind = "relay"
	TransportFake    TransportKind = "fake"
)

// Priority returns route selection preference (lower is better).
func (t TransportKind) Priority() int {
	switch t {
	case TransportUSB:
		return 1
	case TransportWiFi:
		return 2
	case TransportLAN:
		return 2
	case TransportTailnet:
		return 3
	case TransportRelay:
		return 4
	case TransportFake:
		return 5
	default:
		return 99
	}
}

// State is the connection readiness of a discovered device.
type State string

const (
	StateOnline       State = "online"
	StateOffline      State = "offline"
	StateUnauthorized State = "unauthorized" // Needs pairing approval on phone
	StateNeedsSetup   State = "needs_setup"  // e.g. DDI mount or USB pairing required
)

// Common driver errors.
var (
	ErrUnsupported = errors.New("operation unsupported by driver")
	ErrOffline     = errors.New("device offline")
	ErrLocked      = errors.New("device screen locked")
	ErrPausedOwner = errors.New("paused by phone owner")
)

// Info describes a discovered device.
type Info struct {
	ID string `json:"id"`
	// PhysicalID is the stable hardware identity shared by direct and relay routes.
	// ID remains the provider's address when a provider cannot expose a physical ID.
	PhysicalID   string          `json:"physical_id,omitempty"`
	Platform     Platform        `json:"platform"`
	Name         string          `json:"name"`
	Model        string          `json:"model,omitempty"`
	OSVersion    string          `json:"os_version,omitempty"`
	Transport    TransportKind   `json:"transport"`
	Endpoint     string          `json:"endpoint,omitempty"`
	State        State           `json:"state"`
	Detail       string          `json:"detail,omitempty"`
	Capabilities []string        `json:"capabilities,omitempty"`
	Actions      map[string]bool `json:"actions,omitempty"`
	Virtual      bool            `json:"virtual,omitempty"`
	// Route identifies the driver path for gateway priority, such as pinky-usb
	// or loopctrl-relay. It is intentionally diagnostic and optional.
	Route string `json:"route,omitempty"`
}

// ObserveOptions configures a screen read.
type ObserveOptions struct {
	IncludeOCR  bool
	VisibleOnly bool
	BundleID    string
}

// TapOptions configures tap, double-tap, and long-press actions.
type TapOptions struct {
	LongPress  bool
	DoubleTap  bool
	DurationMS int
}

// TypeOptions configures text entry.
type TypeOptions struct {
	Clear  bool
	Submit bool
}

// Key identifies a logical hardware or navigation key.
type Key string

const (
	KeyHome       Key = "home"
	KeyBack       Key = "back"
	KeyEnter      Key = "enter"
	KeyTab        Key = "tab"
	KeyDelete     Key = "delete"
	KeyEscape     Key = "escape"
	KeyVolumeUp   Key = "volume_up"
	KeyVolumeDown Key = "volume_down"
	KeyPower      Key = "power"
)

// TouchAction is a manual pointer event from the mirror viewer.
type TouchAction string

const (
	TouchDown   TouchAction = "down"
	TouchMove   TouchAction = "move"
	TouchUp     TouchAction = "up"
	TouchCancel TouchAction = "cancel"
)

// ScreenshotOptions configures screenshot capture.
type ScreenshotOptions struct {
	Format  string // "jpeg" (default) or "png"
	Scale   float64
	Quality float64
}

// AppInfo describes an installed application.
type AppInfo struct {
	Name     string `json:"name"`
	BundleID string `json:"bundle_id"`
}

// BatchStep is one step inside a device-side batch execution.
type BatchStep struct {
	Method string         `json:"method"`
	Params map[string]any `json:"params,omitempty"`
	Expect map[string]any `json:"expect,omitempty"`
}

// BatchResult summarizes a BatchRunner call.
type BatchResult struct {
	Completed  int    `json:"completed"`
	FailedStep *int   `json:"failed_step,omitempty"`
	Summary    string `json:"summary,omitempty"`
}

// StreamOptions configures a video stream subscription.
type StreamOptions struct {
	Quality string // "low" | "medium" | "high"
	Codec   string // "h264" | "hevc"
	Encrypt bool
}

// StreamConfig carries video decoder initialization parameters.
type StreamConfig struct {
	Codec       string  `json:"codec"`
	Width       int     `json:"width"`
	Height      int     `json:"height"`
	PointWidth  float64 `json:"point_width"`
	PointHeight float64 `json:"point_height"`
	CropWidth   int     `json:"crop_width,omitempty"`
	CropHeight  int     `json:"crop_height,omitempty"`
	Description []byte  `json:"description,omitempty"`
}

// StreamFrame is one encoded video access unit (length-prefixed NALUs in AVCC/HVCC order).
type StreamFrame struct {
	Keyframe    bool
	TimestampUS uint64
	Data        []byte
	Orientation string
}

// AudioFrame is one type-5 stream packet. Data is an AAC-ELD access unit
// unless PCM is true, in which case it is already 48 kHz s16le stereo.
type AudioFrame struct {
	TimestampUS uint64
	Data        []byte
	PCM         bool
}

// PersonPresence describes one connected viewer or operator reported by the phone.
type PersonPresence struct {
	Tok       string `json:"tok"`
	Name      string `json:"name"`
	Kind      string `json:"kind"` // "person" | "agent"
	Watching  bool   `json:"watching"`
	Operating bool   `json:"operating"`
}

// StreamState describes device/stream state updates emitted alongside frames.
type StreamState struct {
	Paused            bool             `json:"paused"`
	Hidden            bool             `json:"hidden"`
	InputBlocked      bool             `json:"input_blocked"`
	Source            string           `json:"source,omitempty"`
	DeviceOrientation string           `json:"device_orientation,omitempty"`
	LAN               []string         `json:"lan,omitempty"`
	People            []PersonPresence `json:"people,omitempty"`
	// HumanOperating is true when another human operator (e.g. direct /remote browser)
	// is actively touching the phone outside this Gateway's session token.
	HumanOperating bool `json:"human_operating,omitempty"`
}

// StreamAction is an action annotation event for mirror overlays.
type StreamAction struct {
	Tok    string `json:"tok,omitempty"`
	Kind   string `json:"kind,omitempty"`
	Method string `json:"method,omitempty"`
	Phase  string `json:"phase,omitempty"`
}

// StreamEvent wraps one message from a Stream.
type StreamEvent struct {
	Config *StreamConfig
	Frame  *StreamFrame
	State  *StreamState
	Action *StreamAction
	Audio  *AudioFrame
	Err    error
}

// Stream is a live screen stream from a device.
type Stream interface {
	Events() <-chan StreamEvent
	RequestKeyFrame(ctx context.Context) error
	Close() error
}

// Device is the core abstraction for an opened mobile device.
type Device interface {
	Info() Info
	Observe(ctx context.Context, opts ObserveOptions) (screen.Screen, error)
	Tap(ctx context.Context, pt screen.Point, opts TapOptions) error
	Swipe(ctx context.Context, from, to screen.Point, durationMS int) error
	Type(ctx context.Context, text string, opts TypeOptions) error
	Key(ctx context.Context, k Key) error
	LaunchApp(ctx context.Context, app string) error
	ListApps(ctx context.Context) ([]AppInfo, error)
	Screenshot(ctx context.Context, opts ScreenshotOptions) ([]byte, string, error)
	Touch(ctx context.Context, action TouchAction, pt screen.Point) error
	OpenStream(ctx context.Context, opts StreamOptions) (Stream, error)
	Close() error
}

// BatchRunner is optionally implemented by devices supporting device-side step batching (run_steps).
type BatchRunner interface {
	RunBatch(ctx context.Context, steps []BatchStep) (BatchResult, error)
}

// Waker is optionally implemented by devices supporting screen wake.
type Waker interface {
	Wake(ctx context.Context) error
}

// Unlocker is optionally implemented by devices supporting PIN unlock.
type Unlocker interface {
	Unlock(ctx context.Context, pin string) error
}

// Backgrounder is optionally implemented by drivers supporting hidden virtual displays (Android 13+).
type Backgrounder interface {
	OpenBackground(ctx context.Context) error
}

// Files is optionally implemented by drivers supporting host-device file exchange.
type Files interface {
	ListFiles(ctx context.Context) ([]string, error)
}

// AudioMode controls whether phone media remains audible and whether the host
// receives a decoded PCM stream.
type AudioMode string

const (
	AudioOff        AudioMode = "off"
	AudioMirror     AudioMode = "mirror"
	AudioPhoneMuted AudioMode = "phone_muted"
	AudioBoth       AudioMode = "both"
	AudioComputer   AudioMode = "computer"
)

type AudioPacket struct {
	PCM []byte
	PTS time.Duration
}

type AudioStream interface {
	SampleRate() int
	Channels() int
	Packets() <-chan AudioPacket
	Err() error
	Close() error
}

type AudioController interface {
	AudioStream(context.Context) (AudioStream, error)
	SetAudioMode(context.Context, AudioMode) error
	AudioMode() AudioMode
}

type Pinch struct {
	Center   screen.Point
	From     int
	To       int
	Duration time.Duration
}

type Pincher interface {
	Pinch(context.Context, Pinch) error
}

type DragStop struct {
	Point screen.Point
	Move  time.Duration
}

type Drag struct {
	From  screen.Point
	Stops []DragStop
}

type Dragger interface {
	Drag(context.Context, Drag) error
}

type ListReader interface {
	ReadList(context.Context, string) (any, error)
}

type Waiter interface {
	WaitFor(context.Context, string, time.Duration) (bool, error)
}

type Logger interface {
	Logs(context.Context, string) (string, error)
}

type TrafficController interface {
	Traffic(context.Context, bool) error
}

type DeviceSettings interface {
	DeviceSettings(context.Context, map[string]any) error
}

type AppManager interface {
	AppInstall(context.Context, []string) error
	AppManage(context.Context, string, string) error
}

// Provider discovers and opens devices over a class of transports.
type Provider interface {
	Name() string
	Discover(ctx context.Context) ([]Info, error)
	Open(ctx context.Context, id string) (Device, error)
}
