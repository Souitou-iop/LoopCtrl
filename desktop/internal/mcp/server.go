// Package mcp exposes the LoopCtrl Desktop Gateway over the Model Context
// Protocol (stdio and Streamable HTTP), supporting both the full 13-tool
// surface and a 10-tool compact profile compatible with CY-Horizon's 12-tool
// shipyard plugin limit.
package mcp

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"strings"
	"sync"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
)

// Profile selects the exposed MCP tool subset.
type Profile string

const (
	ProfileFull    Profile = "full"    // 13 tools
	ProfileCompact Profile = "compact" // 10 tools (<= CY-Horizon 12-tool cap)
)

const serverInstructions = `LoopCtrl Desktop lets you operate real iPhones (over USB, LAN, Tailnet, or Relay) while the user watches, approves risky steps, and can take over at any time.
Start with phone_devices or phone_connect(task). Actions return the settled screen diff (+ added, - removed, ~ changed).
Use element refs ([12]) from the latest screen when possible.
Statuses: settled = done; approval_pending = repeat the exact same call with approval_id; approval_denied / blocked_by_policy = do not retry blindly; user_took_over / paused = call phone_handoff; stopped = end the task.
Never enter passwords or verification codes (blocked by gateway). End with phone_release.`

type toolDef struct {
	Name        string         `json:"name"`
	Description string         `json:"description"`
	InputSchema map[string]any `json:"inputSchema"`
}

type contentBlock struct {
	Type     string `json:"type"`
	Text     string `json:"text,omitempty"`
	Data     string `json:"data,omitempty"`
	MimeType string `json:"mimeType,omitempty"`
}

type callToolResult struct {
	Content []contentBlock `json:"content"`
	IsError bool           `json:"isError,omitempty"`
}

// Server serves MCP requests backed by a gateway.Gateway.
type Server struct {
	gw      *gateway.Gateway
	version string
	profile Profile

	mu sync.Mutex
}

// New constructs an MCP Server.
func New(gw *gateway.Gateway, version string, profile Profile) *Server {
	if version == "" {
		version = "0.1.0"
	}
	if profile == "" {
		profile = ProfileFull
	}
	return &Server{
		gw:      gw,
		version: version,
		profile: profile,
	}
}

// Tools returns the registered tool definitions for the configured profile.
func (s *Server) Tools() []toolDef {
	return toolsForProfile(s.profile)
}

type rpcRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

type rpcResponse struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Result  any             `json:"result,omitempty"`
	Error   *rpcError       `json:"error,omitempty"`
}

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

// HandleRPC processes a single JSON-RPC 2.0 MCP message for sess.
// Returns nil when the incoming message is a JSON-RPC notification (no id).
func (s *Server) HandleRPC(ctx context.Context, sess *gateway.Session, raw []byte) *rpcResponse {
	var req rpcRequest
	if err := json.Unmarshal(raw, &req); err != nil {
		return &rpcResponse{
			JSONRPC: "2.0",
			Error:   &rpcError{Code: -32700, Message: "parse error: " + err.Error()},
		}
	}
	if req.JSONRPC != "" && req.JSONRPC != "2.0" {
		return &rpcResponse{
			JSONRPC: "2.0",
			ID:      req.ID,
			Error:   &rpcError{Code: -32600, Message: "invalid jsonrpc version"},
		}
	}
	isNotif := len(req.ID) == 0 || string(req.ID) == "null"

	switch req.Method {
	case "initialize":
		var initParams struct {
			ProtocolVersion string `json:"protocolVersion"`
			ClientInfo      struct {
				Name string `json:"name"`
			} `json:"clientInfo"`
		}
		_ = json.Unmarshal(req.Params, &initParams)
		proto := "2025-03-26"
		if initParams.ProtocolVersion == "2025-11-25" || initParams.ProtocolVersion == "2024-11-05" {
			proto = initParams.ProtocolVersion
		}
		if isNotif {
			return nil
		}
		return &rpcResponse{
			JSONRPC: "2.0",
			ID:      req.ID,
			Result: map[string]any{
				"protocolVersion": proto,
				"capabilities": map[string]any{
					"tools": map[string]any{},
				},
				"serverInfo": map[string]any{
					"name":    "loopctrl",
					"title":   "LoopCtrl Desktop",
					"version": s.version,
				},
				"instructions": serverInstructions,
			},
		}

	case "notifications/initialized", "notifications/cancelled":
		if isNotif {
			return nil
		}
		return &rpcResponse{JSONRPC: "2.0", ID: req.ID, Result: map[string]any{}}

	case "ping":
		if isNotif {
			return nil
		}
		return &rpcResponse{JSONRPC: "2.0", ID: req.ID, Result: map[string]any{}}

	case "tools/list":
		if isNotif {
			return nil
		}
		return &rpcResponse{
			JSONRPC: "2.0",
			ID:      req.ID,
			Result: map[string]any{
				"tools": s.Tools(),
			},
		}

	case "tools/call":
		if isNotif {
			return nil
		}
		var callParams struct {
			Name      string         `json:"name"`
			Arguments map[string]any `json:"arguments"`
		}
		if err := json.Unmarshal(req.Params, &callParams); err != nil {
			return &rpcResponse{
				JSONRPC: "2.0",
				ID:      req.ID,
				Error:   &rpcError{Code: -32602, Message: "invalid tools/call params"},
			}
		}
		res := s.callTool(ctx, sess, callParams.Name, callParams.Arguments)
		return &rpcResponse{
			JSONRPC: "2.0",
			ID:      req.ID,
			Result:  res,
		}

	default:
		if isNotif {
			return nil
		}
		return &rpcResponse{
			JSONRPC: "2.0",
			ID:      req.ID,
			Error:   &rpcError{Code: -32601, Message: fmt.Sprintf("method %q not found", req.Method)},
		}
	}
}

func actionToMCPResult(res gateway.ActionResult) callToolResult {
	blocks := []contentBlock{{
		Type: "text",
		Text: res.FormatText(),
	}}
	if len(res.Screenshot) > 0 {
		mime := res.MimeType
		if mime == "" {
			mime = "image/jpeg"
		}
		blocks = append(blocks, contentBlock{
			Type:     "image",
			Data:     base64.StdEncoding.EncodeToString(res.Screenshot),
			MimeType: mime,
		})
	}
	return callToolResult{
		Content: blocks,
		IsError: res.Status == gateway.StatusError,
	}
}

func strArg(args map[string]any, key string) string {
	v, ok := args[key]
	if !ok || v == nil {
		return ""
	}
	s, _ := v.(string)
	return s
}

func boolArg(args map[string]any, key string) bool {
	v, ok := args[key]
	if !ok || v == nil {
		return false
	}
	b, _ := v.(bool)
	return b
}

func intArg(args map[string]any, key string) int {
	v, ok := args[key]
	if !ok || v == nil {
		return 0
	}
	switch n := v.(type) {
	case float64:
		return int(n)
	case int:
		return n
	default:
		return 0
	}
}

func floatArg(args map[string]any, key string) (float64, bool) {
	v, ok := args[key]
	if !ok || v == nil {
		return 0, false
	}
	switch n := v.(type) {
	case float64:
		return n, true
	case int:
		return float64(n), true
	default:
		return 0, false
	}
}

func strSliceArg(args map[string]any, key string) []string {
	v, ok := args[key]
	if !ok || v == nil {
		return nil
	}
	arr, ok := v.([]any)
	if !ok {
		return nil
	}
	var out []string
	for _, item := range arr {
		if s, ok := item.(string); ok && strings.TrimSpace(s) != "" {
			out = append(out, s)
		}
	}
	return out
}
