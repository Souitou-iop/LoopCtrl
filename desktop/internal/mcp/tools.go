package mcp

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

func objSchema(props map[string]any, required ...string) map[string]any {
	s := map[string]any{
		"type":                 "object",
		"properties":           props,
		"additionalProperties": false,
	}
	if len(required) > 0 {
		s["required"] = required
	}
	return s
}

func allTools() []toolDef {
	return []toolDef{
		{
			Name:        "phone_devices",
			Description: "List phones known to the gateway with transport (usb/lan/tailnet/relay/fake) and status.",
			InputSchema: objSchema(map[string]any{}),
		},
		{
			Name:        "phone_connect",
			Description: "Lease a phone for a named task and return its initial screen.",
			InputSchema: objSchema(map[string]any{
				"device":    map[string]any{"type": "string", "description": "Device id or name"},
				"task":      map[string]any{"type": "string", "description": "One-line task description"},
				"apps":      map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
				"read_only": map[string]any{"type": "boolean"},
			}, "task"),
		},
		{
			Name:        "phone_release",
			Description: "End the current task and release the phone lease.",
			InputSchema: objSchema(map[string]any{
				"device":  map[string]any{"type": "string"},
				"outcome": map[string]any{"type": "string", "enum": []string{"done", "failed", "partial", "cancelled"}},
				"summary": map[string]any{"type": "string"},
			}),
		},
		{
			Name:        "phone_observe",
			Description: "Read the current screen element tree, and optionally include a JPEG screenshot.",
			InputSchema: objSchema(map[string]any{
				"device":     map[string]any{"type": "string"},
				"screenshot": map[string]any{"type": "boolean"},
			}),
		},
		{
			Name:        "phone_tap",
			Description: "Tap a UI element by ref or screen coordinates (x,y).",
			InputSchema: objSchema(map[string]any{
				"device":      map[string]any{"type": "string"},
				"ref":         map[string]any{"type": "integer"},
				"x":           map[string]any{"type": "number"},
				"y":           map[string]any{"type": "number"},
				"long_press":  map[string]any{"type": "boolean"},
				"double_tap":  map[string]any{"type": "boolean"},
				"intent":      map[string]any{"type": "string"},
				"approval_id": map[string]any{"type": "string"},
			}),
		},
		{
			Name:        "phone_type",
			Description: "Enter text into the focused input or a specific ref.",
			InputSchema: objSchema(map[string]any{
				"device":      map[string]any{"type": "string"},
				"text":        map[string]any{"type": "string"},
				"ref":         map[string]any{"type": "integer"},
				"clear":       map[string]any{"type": "boolean"},
				"submit":      map[string]any{"type": "boolean"},
				"intent":      map[string]any{"type": "string"},
				"approval_id": map[string]any{"type": "string"},
			}, "text"),
		},
		{
			Name:        "phone_swipe",
			Description: "Swipe by direction (up/down/left/right) or explicit from/to points.",
			InputSchema: objSchema(map[string]any{
				"device":      map[string]any{"type": "string"},
				"direction":   map[string]any{"type": "string", "enum": []string{"up", "down", "left", "right"}},
				"from_x":      map[string]any{"type": "number"},
				"from_y":      map[string]any{"type": "number"},
				"to_x":        map[string]any{"type": "number"},
				"to_y":        map[string]any{"type": "number"},
				"duration_ms": map[string]any{"type": "integer"},
				"intent":      map[string]any{"type": "string"},
				"approval_id": map[string]any{"type": "string"},
			}),
		},
		{
			Name:        "phone_key",
			Description: "Press a device key such as home, back, enter, delete, volume_up, volume_down.",
			InputSchema: objSchema(map[string]any{
				"device":      map[string]any{"type": "string"},
				"key":         map[string]any{"type": "string", "enum": []string{"home", "back", "enter", "tab", "delete", "escape", "volume_up", "volume_down", "power"}},
				"intent":      map[string]any{"type": "string"},
				"approval_id": map[string]any{"type": "string"},
			}, "key"),
		},
		{
			Name:        "phone_launch",
			Description: "Launch an iOS app by display name or bundle ID.",
			InputSchema: objSchema(map[string]any{
				"device":      map[string]any{"type": "string"},
				"app":         map[string]any{"type": "string"},
				"intent":      map[string]any{"type": "string"},
				"approval_id": map[string]any{"type": "string"},
			}, "app"),
		},
		{
			Name:        "phone_apps",
			Description: "List installed apps within the session scope.",
			InputSchema: objSchema(map[string]any{
				"device": map[string]any{"type": "string"},
				"query":  map[string]any{"type": "string"},
			}),
		},
		{
			Name:        "phone_batch",
			Description: "Execute a batch of non-risky device steps in one round trip.",
			InputSchema: objSchema(map[string]any{
				"device": map[string]any{"type": "string"},
				"steps": map[string]any{
					"type": "array",
					"items": map[string]any{
						"type": "object",
						"properties": map[string]any{
							"method": map[string]any{"type": "string"},
							"params": map[string]any{"type": "object"},
							"expect": map[string]any{"type": "object"},
						},
						"required": []string{"method"},
					},
				},
			}, "steps"),
		},
		{
			Name:        "phone_request_approval",
			Description: "Explicitly ask the person (or CY-Horizon approvals) before proceeding.",
			InputSchema: objSchema(map[string]any{
				"device":      map[string]any{"type": "string"},
				"summary":     map[string]any{"type": "string"},
				"details":     map[string]any{"type": "string"},
				"approval_id": map[string]any{"type": "string"},
			}, "summary"),
		},
		{
			Name:        "phone_handoff",
			Description: "Wait for the person to hand control back after takeover or setup.",
			InputSchema: objSchema(map[string]any{
				"device": map[string]any{"type": "string"},
				"reason": map[string]any{"type": "string"},
			}, "reason"),
		},
		{Name: "phone_pinch", Description: "Pinch the screen around a center point.", InputSchema: objSchema(map[string]any{"device": map[string]any{"type": "string"}, "x": map[string]any{"type": "number"}, "y": map[string]any{"type": "number"}, "from": map[string]any{"type": "integer"}, "to": map[string]any{"type": "integer"}, "duration_ms": map[string]any{"type": "integer"}, "intent": map[string]any{"type": "string"}, "approval_id": map[string]any{"type": "string"}})},
		{Name: "phone_drag", Description: "Drag through screen coordinates.", InputSchema: objSchema(map[string]any{"device": map[string]any{"type": "string"}, "from_x": map[string]any{"type": "number"}, "from_y": map[string]any{"type": "number"}, "to_x": map[string]any{"type": "number"}, "to_y": map[string]any{"type": "number"}, "duration_ms": map[string]any{"type": "integer"}, "intent": map[string]any{"type": "string"}, "approval_id": map[string]any{"type": "string"}})},
		{Name: "phone_read_list", Description: "Read a scrollable list using the shared observe and diff path.", InputSchema: objSchema(map[string]any{"device": map[string]any{"type": "string"}, "query": map[string]any{"type": "string"}})},
		{Name: "phone_wait_for", Description: "Wait until text appears on the current screen.", InputSchema: objSchema(map[string]any{"device": map[string]any{"type": "string"}, "query": map[string]any{"type": "string"}, "timeout_ms": map[string]any{"type": "integer"}}, "query")},
		{Name: "phone_files", Description: "List the device Pinky files area.", InputSchema: objSchema(map[string]any{"device": map[string]any{"type": "string"}})},
		{Name: "phone_app", Description: "Install, stop, or uninstall an app through the shared policy gate.", InputSchema: objSchema(map[string]any{"device": map[string]any{"type": "string"}, "action": map[string]any{"type": "string"}, "id": map[string]any{"type": "string"}, "paths": map[string]any{"type": "array", "items": map[string]any{"type": "string"}}, "intent": map[string]any{"type": "string"}, "approval_id": map[string]any{"type": "string"}}, "action")},
		{Name: "phone_logs", Description: "Read app-scoped device logs.", InputSchema: objSchema(map[string]any{"device": map[string]any{"type": "string"}, "app": map[string]any{"type": "string"}})},
		{Name: "phone_traffic", Description: "Toggle device traffic diagnostics through policy.", InputSchema: objSchema(map[string]any{"device": map[string]any{"type": "string"}, "on": map[string]any{"type": "boolean"}, "intent": map[string]any{"type": "string"}, "approval_id": map[string]any{"type": "string"}})},
		{Name: "phone_device", Description: "Apply supported device settings through policy.", InputSchema: objSchema(map[string]any{"device": map[string]any{"type": "string"}, "settings": map[string]any{"type": "object"}, "intent": map[string]any{"type": "string"}, "approval_id": map[string]any{"type": "string"}}, "settings")},
	}
}

var compactSet = map[string]bool{
	"phone_devices": true,
	"phone_connect": true,
	"phone_release": true,
	"phone_observe": true,
	"phone_tap":     true,
	"phone_type":    true,
	"phone_swipe":   true,
	"phone_key":     true,
	"phone_launch":  true,
	"phone_handoff": true,
}

func toolsForProfile(p Profile) []toolDef {
	all := allTools()
	if p != ProfileCompact {
		return all
	}
	out := make([]toolDef, 0, len(compactSet))
	for _, t := range all {
		if compactSet[t.Name] {
			out = append(out, t)
		}
	}
	return out
}

func (s *Server) callTool(ctx context.Context, sess *gateway.Session, name string, args map[string]any) callToolResult {
	if s.profile == ProfileCompact && !compactSet[name] {
		return actionToMCPResult(gateway.ActionResult{
			Status:    gateway.StatusError,
			ErrorCode: "not_found",
			Message:   fmt.Sprintf("tool %q is not enabled in compact profile", name),
		})
	}

	switch name {
	case "phone_devices":
		devs := s.gw.Devices()
		var lines []string
		for _, d := range devs {
			lines = append(lines, fmt.Sprintf("%s (%s) · %s · %s · %s", d.Info.Name, d.Info.ID, d.Info.Transport, d.Status, d.StatusLine))
		}
		if len(lines) == 0 {
			lines = append(lines, "no devices discovered")
		}
		return callToolResult{Content: []contentBlock{{Type: "text", Text: strings.Join(lines, "\n")}}}

	case "phone_connect":
		res := sess.Connect(ctx, gateway.ConnectRequest{
			Device:   strArg(args, "device"),
			Task:     strArg(args, "task"),
			Apps:     strSliceArg(args, "apps"),
			ReadOnly: boolArg(args, "read_only"),
		})
		return actionToMCPResult(res)

	case "phone_release":
		outcome := strArg(args, "outcome")
		if outcome == "" {
			outcome = "done"
		}
		return actionToMCPResult(sess.Release(ctx, strArg(args, "device"), outcome, strArg(args, "summary")))

	case "phone_observe":
		return actionToMCPResult(sess.Observe(ctx, strArg(args, "device"), boolArg(args, "screenshot")))

	case "phone_tap":
		x, hasX := floatArg(args, "x")
		y, hasY := floatArg(args, "y")
		return actionToMCPResult(sess.Tap(ctx, gateway.TapParams{
			Device:     strArg(args, "device"),
			Ref:        intArg(args, "ref"),
			X:          x,
			Y:          y,
			HasCoords:  hasX && hasY,
			LongPress:  boolArg(args, "long_press"),
			DoubleTap:  boolArg(args, "double_tap"),
			Intent:     strArg(args, "intent"),
			ApprovalID: strArg(args, "approval_id"),
		}))

	case "phone_type":
		return actionToMCPResult(sess.Type(ctx, gateway.TypeParams{
			Device:     strArg(args, "device"),
			Text:       strArg(args, "text"),
			Ref:        intArg(args, "ref"),
			Clear:      boolArg(args, "clear"),
			Submit:     boolArg(args, "submit"),
			Intent:     strArg(args, "intent"),
			ApprovalID: strArg(args, "approval_id"),
		}))

	case "phone_swipe":
		fx, hasFX := floatArg(args, "from_x")
		fy, hasFY := floatArg(args, "from_y")
		tx, hasTX := floatArg(args, "to_x")
		ty, hasTY := floatArg(args, "to_y")
		return actionToMCPResult(sess.Swipe(ctx, gateway.SwipeParams{
			Device:     strArg(args, "device"),
			Direction:  strArg(args, "direction"),
			From:       screen.Point{X: fx, Y: fy},
			To:         screen.Point{X: tx, Y: ty},
			HasCoords:  hasFX && hasFY && hasTX && hasTY,
			DurationMS: intArg(args, "duration_ms"),
			Intent:     strArg(args, "intent"),
			ApprovalID: strArg(args, "approval_id"),
		}))

	case "phone_key":
		return actionToMCPResult(sess.Key(
			ctx,
			strArg(args, "device"),
			driver.Key(strArg(args, "key")),
			strArg(args, "intent"),
			strArg(args, "approval_id"),
		))

	case "phone_launch":
		return actionToMCPResult(sess.Launch(
			ctx,
			strArg(args, "device"),
			strArg(args, "app"),
			strArg(args, "intent"),
			strArg(args, "approval_id"),
		))

	case "phone_apps":
		return actionToMCPResult(sess.Apps(ctx, strArg(args, "device"), strArg(args, "query")))

	case "phone_batch":
		rawSteps, _ := json.Marshal(args["steps"])
		var steps []driver.BatchStep
		if err := json.Unmarshal(rawSteps, &steps); err != nil {
			return actionToMCPResult(gateway.ActionResult{
				Status:    gateway.StatusError,
				ErrorCode: "invalid_argument",
				Message:   "invalid steps array",
			})
		}
		return actionToMCPResult(sess.Batch(ctx, strArg(args, "device"), steps))

	case "phone_request_approval":
		return actionToMCPResult(sess.RequestApproval(
			ctx,
			strArg(args, "device"),
			strArg(args, "summary"),
			strArg(args, "details"),
			strArg(args, "approval_id"),
		))

	case "phone_handoff":
		return actionToMCPResult(sess.Handoff(ctx, strArg(args, "device"), strArg(args, "reason")))

	case "phone_pinch", "phone_drag", "phone_read_list", "phone_wait_for", "phone_files", "phone_app", "phone_logs", "phone_traffic", "phone_device":
		return actionToMCPResult(sess.Extended(ctx, name, strArg(args, "device"), args))

	default:
		return actionToMCPResult(gateway.ActionResult{
			Status:    gateway.StatusError,
			ErrorCode: "not_found",
			Message:   fmt.Sprintf("unknown tool %q", name),
		})
	}
}
