package mcp

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
)

// HTTPPath is the Streamable HTTP endpoint path.
const HTTPPath = "/mcp"

const sessionIDHeader = "Mcp-Session-Id"

// HTTP serves MCP over Streamable HTTP with Bearer token auth, DNS-rebinding
// protection, and session/sessionless client management.
type HTTP struct {
	srv          *Server
	token        string
	allowedHosts map[string]bool

	mu          sync.Mutex
	sessions    map[string]*httpSession
	sessionless map[string]*httpSession // keyed by User-Agent
}

type httpSession struct {
	id       string
	gwSess   *gateway.Session
	lastUsed time.Time
}

// HTTPHandler returns a Streamable HTTP handler protected by token.
func (s *Server) HTTPHandler(token string, allowedHosts ...string) *HTTP {
	allowed := map[string]bool{}
	for _, h := range allowedHosts {
		if h = strings.ToLower(strings.TrimSpace(h)); h != "" {
			allowed[h] = true
		}
	}
	return &HTTP{
		srv:          s,
		token:        token,
		allowedHosts: allowed,
		sessions:     make(map[string]*httpSession),
		sessionless:  make(map[string]*httpSession),
	}
}

func (h *HTTP) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != HTTPPath {
		http.NotFound(w, r)
		return
	}
	// Refuse cross-origin browser requests and DNS rebinding hosts.
	if r.Header.Get("Origin") != "" {
		http.Error(w, "forbidden origin", http.StatusForbidden)
		return
	}
	if !h.hostAllowed(r.Host) {
		http.Error(w, "forbidden host", http.StatusForbidden)
		return
	}
	if !h.authorized(r) {
		w.Header().Set("WWW-Authenticate", `Bearer realm="loopctrl"`)
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}

	switch r.Method {
	case http.MethodGet:
		if r.Header.Get(sessionIDHeader) == "" {
			w.Header().Set("Allow", "POST, DELETE")
			http.Error(w, "GET requires Mcp-Session-Id; send requests via POST", http.StatusMethodNotAllowed)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))

	case http.MethodDelete:
		if sid := r.Header.Get(sessionIDHeader); sid != "" {
			h.closeSession(sid)
		}
		w.WriteHeader(http.StatusNoContent)

	case http.MethodPost:
		body, err := io.ReadAll(io.LimitReader(r.Body, 16<<20))
		if err != nil {
			http.Error(w, "failed to read body", http.StatusBadRequest)
			return
		}
		h.handlePost(w, r, body)

	default:
		w.Header().Set("Allow", "POST, DELETE, GET")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

func (h *HTTP) handlePost(w http.ResponseWriter, r *http.Request, body []byte) {
	var probe struct {
		Method string `json:"method"`
		Params struct {
			ClientInfo struct {
				Name string `json:"name"`
			} `json:"clientInfo"`
		} `json:"params"`
	}
	_ = json.Unmarshal(body, &probe)

	sid := r.Header.Get(sessionIDHeader)
	ua := r.Header.Get("User-Agent")
	if ua == "" {
		ua = "agent"
	}

	var hs *httpSession
	if sid != "" {
		hs = h.getSession(sid)
		if hs == nil {
			http.Error(w, "unknown or expired Mcp-Session-Id", http.StatusNotFound)
			return
		}
	} else if probe.Method == "initialize" {
		name := probe.Params.ClientInfo.Name
		if name == "" {
			name = ua
		}
		hs = h.openSession(name+" (remote)", ua)
		sid = hs.id
	} else {
		hs = h.getOrCreateSessionless(ua)
		sid = hs.id
	}

	resp := h.srv.HandleRPC(r.Context(), hs.gwSess, body)
	if resp == nil {
		w.Header().Set(sessionIDHeader, sid)
		w.WriteHeader(http.StatusAccepted)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set(sessionIDHeader, sid)
	_ = json.NewEncoder(w).Encode(resp)
}

// CloseSessions closes all active HTTP MCP sessions and their leases.
func (h *HTTP) CloseSessions() {
	h.mu.Lock()
	all := make([]*httpSession, 0, len(h.sessions))
	for _, s := range h.sessions {
		all = append(all, s)
	}
	h.sessions = make(map[string]*httpSession)
	h.sessionless = make(map[string]*httpSession)
	h.mu.Unlock()
	for _, s := range all {
		s.gwSess.Close()
	}
}

func (h *HTTP) openSession(agentName, ua string) *httpSession {
	b := make([]byte, 12)
	_, _ = rand.Read(b)
	id := "mcp_" + hex.EncodeToString(b)
	hs := &httpSession{
		id:       id,
		gwSess:   h.srv.gw.OpenSession(agentName, true),
		lastUsed: time.Now(),
	}
	h.mu.Lock()
	h.sessions[id] = hs
	h.sessionless[ua] = hs
	h.mu.Unlock()
	return hs
}

func (h *HTTP) getSession(id string) *httpSession {
	h.mu.Lock()
	defer h.mu.Unlock()
	hs := h.sessions[id]
	if hs != nil {
		hs.lastUsed = time.Now()
	}
	return hs
}

func (h *HTTP) getOrCreateSessionless(ua string) *httpSession {
	h.mu.Lock()
	if hs, ok := h.sessionless[ua]; ok {
		hs.lastUsed = time.Now()
		h.mu.Unlock()
		return hs
	}
	h.mu.Unlock()
	return h.openSession(ua+" (remote)", ua)
}

func (h *HTTP) closeSession(id string) {
	h.mu.Lock()
	hs := h.sessions[id]
	delete(h.sessions, id)
	for ua, cur := range h.sessionless {
		if cur != nil && cur.id == id {
			delete(h.sessionless, ua)
		}
	}
	h.mu.Unlock()
	if hs != nil {
		hs.gwSess.Close()
	}
}

func (h *HTTP) authorized(r *http.Request) bool {
	if h.token == "" {
		return true
	}
	auth := r.Header.Get("Authorization")
	const prefix = "Bearer "
	if !strings.HasPrefix(auth, prefix) {
		return false
	}
	got := auth[len(prefix):]
	return subtle.ConstantTimeCompare([]byte(got), []byte(h.token)) == 1
}

func (h *HTTP) hostAllowed(rawHost string) bool {
	if rawHost == "" {
		return false
	}
	host := rawHost
	if hPart, _, err := net.SplitHostPort(rawHost); err == nil {
		host = hPart
	}
	host = strings.ToLower(strings.Trim(host, "[]"))
	if host == "localhost" || h.allowedHosts[host] {
		return true
	}
	addr, err := netip.ParseAddr(host)
	return err == nil && addr.IsLoopback()
}
