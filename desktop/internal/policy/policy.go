// Package policy implements LoopCtrl Desktop's gateway-enforced safety rules.
// Rules execute in the gateway rather than relying on agent prompt compliance.
package policy

import (
	"regexp"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

// Decision is the outcome of a policy check.
type Decision string

const (
	Allow Decision = "allow"
	Ask   Decision = "ask"
	Deny  Decision = "deny"
)

// Preset controls which categories require human confirmation.
type Preset string

const (
	PresetPaymentsOnly              Preset = "payments"
	PresetPaymentsMessagesDeletions Preset = "payments_messages_deletions"
	PresetEveryAction               Preset = "every_action"
)

// ActionContext describes the candidate tool call and current screen state.
type ActionContext struct {
	Tool          string
	Screen        screen.Screen
	Target        *screen.Element
	Text          string
	Submit        bool
	LaunchApp     string
	ReadOnly      bool
	AppAllowlist  []string
	TaskAllowed   map[string]bool // kind -> allowed for this task (e.g. "Messages": true)
	UnblockedApps map[string]bool // bundleID/name lower -> unblocked for this task
}

// Verdict explains the policy decision.
type Verdict struct {
	Decision  Decision `json:"decision"`
	Rule      string   `json:"rule,omitempty"`
	Kind      string   `json:"kind,omitempty"`
	Reason    string   `json:"reason,omitempty"`
	HardBlock bool     `json:"hard_block,omitempty"` // Enforced even in external approval mode
}

// Engine evaluates actions against a Preset and blocked/sensitive rules.
type Engine struct {
	Preset      Preset
	BlockedApps []string
}

// DefaultEngine returns the default PaymentsOnly policy engine.
func DefaultEngine(preset Preset) *Engine {
	if preset == "" {
		preset = PresetPaymentsOnly
	}
	return &Engine{
		Preset:      preset,
		BlockedApps: defaultBlockedApps(),
	}
}

var amountRe = regexp.MustCompile(`(?i)(?:[$¥€£₹]\s*\d|\b\d+(?:\.\d+)?\s*(?:usd|rmb|cny|eur|gbp|usdt|usdc|eth|btc)\b)`)

// Evaluate returns the Verdict for ctx.
func (e *Engine) Evaluate(ctx ActionContext) Verdict {
	// 1. Blocked apps (finance, wallets, password managers): HardBlock.
	if blocked, name := e.isBlockedApp(ctx.Screen.BundleID, ctx.Screen.AppName, ctx.UnblockedApps); blocked {
		return Verdict{
			Decision:  Deny,
			Rule:      "blocked_app",
			Kind:      "Blocked apps",
			Reason:    "App is blocked for agent privacy/security: " + name,
			HardBlock: true,
		}
	}
	if ctx.Tool == "phone_launch" && ctx.LaunchApp != "" {
		if blocked, name := e.isBlockedApp(ctx.LaunchApp, ctx.LaunchApp, ctx.UnblockedApps); blocked {
			return Verdict{
				Decision:  Deny,
				Rule:      "blocked_app",
				Kind:      "Blocked apps",
				Reason:    "App is blocked for agent privacy/security: " + name,
				HardBlock: true,
			}
		}
	}

	// 2. Per-task app scope allowlist.
	if len(ctx.AppAllowlist) > 0 {
		targetApp := ctx.LaunchApp
		if targetApp == "" {
			targetApp = ctx.Screen.BundleID
		}
		if !isSystemShell(targetApp) && !inAllowlist(targetApp, ctx.Screen.AppName, ctx.AppAllowlist) {
			return Verdict{
				Decision: Deny,
				Rule:     "scope_denied",
				Reason:   "App is outside the task's allow-list: " + targetApp,
			}
		}
	}

	// 3. Credentials / password / OTP input refusal: HardBlock.
	if ctx.Tool == "phone_type" {
		if isSensitiveTarget(ctx.Target, ctx.Screen) {
			return Verdict{
				Decision:  Deny,
				Rule:      "credentials",
				Kind:      "Credentials",
				Reason:    "Typing into password or verification-code fields is blocked by policy",
				HardBlock: true,
			}
		}
	}

	// Pure observation tools pass after blocked_app/scope checks.
	if ctx.Tool == "phone_observe" || ctx.Tool == "phone_apps" || ctx.Tool == "phone_devices" {
		return Verdict{Decision: Allow}
	}

	// Classify risk category of this action.
	kind, rule, reason := e.classifyRisk(ctx)

	// 4. Read-only mode denies any Ask-level action and any non-search typing.
	if ctx.ReadOnly {
		if ctx.Tool == "phone_type" {
			target := resolveInputTarget(ctx.Target, ctx.Screen)
			if target == nil || !target.IsSearchField() {
				return Verdict{
					Decision: Deny,
					Rule:     "Read-only",
					Reason:   "Read-only task allows typing only into search fields",
				}
			}
		}
		if kind != "" {
			return Verdict{
				Decision: Deny,
				Rule:     "Read-only",
				Reason:   "Read-only task refuses mutating action (" + rule + ")",
			}
		}
		return Verdict{Decision: Allow}
	}

	// 5. Evaluate preset & task grants.
	if kind == "" {
		if e.Preset == PresetEveryAction && isMutatingTool(ctx.Tool) {
			if ctx.TaskAllowed["All actions"] {
				return Verdict{Decision: Allow}
			}
			return Verdict{
				Decision: Ask,
				Rule:     "every_action",
				Kind:     "All actions",
				Reason:   "Every-action approval preset requires confirmation for " + ctx.Tool,
			}
		}
		return Verdict{Decision: Allow}
	}

	if ctx.TaskAllowed[kind] {
		return Verdict{Decision: Allow}
	}

	switch e.Preset {
	case PresetPaymentsOnly:
		if kind == "Payments" {
			return Verdict{Decision: Ask, Rule: rule, Kind: kind, Reason: reason}
		}
		return Verdict{Decision: Allow}
	case PresetPaymentsMessagesDeletions, PresetEveryAction:
		return Verdict{Decision: Ask, Rule: rule, Kind: kind, Reason: reason}
	default:
		if kind == "Payments" {
			return Verdict{Decision: Ask, Rule: rule, Kind: kind, Reason: reason}
		}
		return Verdict{Decision: Allow}
	}
}
