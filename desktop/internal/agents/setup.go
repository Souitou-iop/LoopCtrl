// Package agents detects local MCP-capable AI coding agents (Claude Code,
// Codex, Cursor, Gemini CLI) and manages one-click connection and backup of
// LoopCtrl Desktop MCP configurations and skills.
package agents

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/pelletier/go-toml/v2"
)

// State reports whether an agent is configured to run this LoopCtrl Desktop binary.
type State int

const (
	NotConnected State = iota
	Connected
	Outdated
)

func (s State) String() string {
	switch s {
	case Connected:
		return "Connected"
	case Outdated:
		return "Outdated"
	default:
		return "Not connected"
	}
}

// Env overrides host environment discovery (used in tests).
type Env struct {
	Home       string
	Executable string
	DataDir    string
	LookPath   func(string) (string, error)
}

func (e *Env) home() string {
	if e.Home != "" {
		return e.Home
	}
	h, _ := os.UserHomeDir()
	return h
}

func (e *Env) exe() string {
	if e.Executable != "" {
		return e.Executable
	}
	p, err := os.Executable()
	if err == nil && p != "" {
		if real, rerr := filepath.EvalSymlinks(p); rerr == nil {
			return real
		}
		return p
	}
	return "loopctrl-desktop"
}

func (e *Env) dataDir() string {
	if e.DataDir != "" {
		return e.DataDir
	}
	return filepath.Join(e.home(), ".loopctrl", "desktop")
}

func (e *Env) lookPath(bin string) bool {
	if e.LookPath != nil {
		p, err := e.LookPath(bin)
		return err == nil && p != ""
	}
	p, err := exec.LookPath(bin)
	return err == nil && p != ""
}

// Status describes one known AI agent integration on the local machine.
type Status struct {
	ID           string
	Name         string
	Found        bool
	State        State
	SettingsPath string
	SkillPath    string
	Command      string
	Problem      string
}

// Result records files touched during Connect or Disconnect.
type Result struct {
	Backups      []string
	SettingsPath string
	SkillPath    string
}

// Setup discovers agents and safely connects/disconnects LoopCtrl Desktop MCP.
type Setup struct {
	Env        Env
	ServerName string
	mu         sync.Mutex
}

// ErrUnknownAgent indicates an unrecognized agent ID.
var ErrUnknownAgent = errors.New("unknown agent")

type agentSpec struct {
	id         string
	name       string
	format     string // "json" | "toml"
	settings   func(*Env) string
	skillDir   func(*Env) string
	binaryHint string
}

func catalog() []agentSpec {
	return []agentSpec{
		{
			id:         "claude-code",
			name:       "Claude Code",
			format:     "json",
			binaryHint: "claude",
			settings: func(e *Env) string {
				return filepath.Join(e.home(), ".claude.json")
			},
			skillDir: func(e *Env) string {
				return filepath.Join(e.home(), ".claude", "skills", "loopctrl")
			},
		},
		{
			id:         "codex",
			name:       "Codex",
			format:     "toml",
			binaryHint: "codex",
			settings: func(e *Env) string {
				return filepath.Join(e.home(), ".codex", "config.toml")
			},
			skillDir: func(e *Env) string {
				return filepath.Join(e.home(), ".codex", "skills", "loopctrl")
			},
		},
		{
			id:         "cursor",
			name:       "Cursor",
			format:     "json",
			binaryHint: "cursor",
			settings: func(e *Env) string {
				return filepath.Join(e.home(), ".cursor", "mcp.json")
			},
		},
		{
			id:         "gemini",
			name:       "Gemini CLI",
			format:     "json",
			binaryHint: "gemini",
			settings: func(e *Env) string {
				return filepath.Join(e.home(), ".gemini", "settings.json")
			},
			skillDir: func(e *Env) string {
				return filepath.Join(e.home(), ".gemini", "skills", "loopctrl")
			},
		},
	}
}

func (s *Setup) serverName() string {
	if s.ServerName != "" {
		return s.ServerName
	}
	return "loopctrl"
}

// Find inspects all supported AI agents on this computer.
func (s *Setup) Find() []Status {
	s.mu.Lock()
	defer s.mu.Unlock()

	specs := catalog()
	out := make([]Status, 0, len(specs))
	for _, sp := range specs {
		out = append(out, s.inspectLocked(sp))
	}
	return out
}

// Connect writes LoopCtrl Desktop's MCP entry and SKILL.md for agent id,
// creating a backup of any pre-existing configuration file first.
func (s *Setup) Connect(id string) (Result, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	sp, ok := findSpec(id)
	if !ok {
		return Result{}, fmt.Errorf("%w: %s", ErrUnknownAgent, id)
	}
	settingsPath := sp.settings(&s.Env)
	var backups []string

	if bkp, err := s.backupIfExists(sp.id, settingsPath); err != nil {
		return Result{}, err
	} else if bkp != "" {
		backups = append(backups, bkp)
	}

	exe := s.Env.exe()
	args := []string{"mcp"}
	name := s.serverName()

	switch sp.format {
	case "json":
		if err := upsertJSONServer(settingsPath, name, exe, args); err != nil {
			return Result{}, err
		}
	case "toml":
		if err := upsertTOMLServer(settingsPath, name, exe, args); err != nil {
			return Result{}, err
		}
	}

	res := Result{
		Backups:      backups,
		SettingsPath: settingsPath,
	}
	if sp.skillDir != nil {
		sDir := sp.skillDir(&s.Env)
		skillPath := filepath.Join(sDir, "SKILL.md")
		if err := os.MkdirAll(sDir, 0o755); err != nil {
			return Result{}, err
		}
		if err := os.WriteFile(skillPath, []byte(SkillMarkdown), 0o644); err != nil {
			return Result{}, err
		}
		res.SkillPath = skillPath
	}
	return res, nil
}

// Disconnect removes LoopCtrl Desktop's MCP entry (and its SKILL.md if present),
// backing up the existing config file beforehand.
func (s *Setup) Disconnect(id string) (Result, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	sp, ok := findSpec(id)
	if !ok {
		return Result{}, fmt.Errorf("%w: %s", ErrUnknownAgent, id)
	}
	settingsPath := sp.settings(&s.Env)
	var backups []string
	if bkp, err := s.backupIfExists(sp.id, settingsPath); err != nil {
		return Result{}, err
	} else if bkp != "" {
		backups = append(backups, bkp)
	}

	name := s.serverName()
	if _, err := os.Stat(settingsPath); err == nil {
		switch sp.format {
		case "json":
			if err := removeJSONServer(settingsPath, name); err != nil {
				return Result{}, err
			}
		case "toml":
			if err := removeTOMLServer(settingsPath, name); err != nil {
				return Result{}, err
			}
		}
	}

	res := Result{
		Backups:      backups,
		SettingsPath: settingsPath,
	}
	if sp.skillDir != nil {
		skillPath := filepath.Join(sp.skillDir(&s.Env), "SKILL.md")
		_ = os.Remove(skillPath)
		res.SkillPath = skillPath
	}
	return res, nil
}

func (s *Setup) inspectLocked(sp agentSpec) Status {
	settingsPath := sp.settings(&s.Env)
	st := Status{
		ID:           sp.id,
		Name:         sp.name,
		SettingsPath: settingsPath,
	}
	if sp.skillDir != nil {
		st.SkillPath = filepath.Join(sp.skillDir(&s.Env), "SKILL.md")
	}

	_, dirErr := os.Stat(filepath.Dir(settingsPath))
	_, fileErr := os.Stat(settingsPath)
	st.Found = dirErr == nil || fileErr == nil || (sp.binaryHint != "" && s.Env.lookPath(sp.binaryHint))

	if fileErr != nil {
		return st
	}

	cmd, args, ok, err := readServerEntry(settingsPath, sp.format, s.serverName())
	if err != nil {
		st.Problem = err.Error()
		return st
	}
	if !ok {
		return st
	}

	st.Command = strings.TrimSpace(strings.Join(append([]string{cmd}, args...), " "))
	wantExe := s.Env.exe()
	wantArgs := []string{"mcp"}

	if cmd == wantExe && reflect.DeepEqual(args, wantArgs) {
		st.State = Connected
	} else {
		st.State = Outdated
	}
	if st.State == Connected && st.SkillPath != "" {
		raw, err := os.ReadFile(st.SkillPath)
		if err != nil || string(raw) != SkillMarkdown {
			st.State = Outdated
		}
	}
	return st
}

func (s *Setup) backupIfExists(agentID, target string) (string, error) {
	raw, err := os.ReadFile(target)
	if errors.Is(err, os.ErrNotExist) {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	bkpDir := filepath.Join(s.Env.dataDir(), "agents", "backups", agentID)
	if err := os.MkdirAll(bkpDir, 0o700); err != nil {
		return "", err
	}
	name := time.Now().Format("20060102-150405.000") + filepath.Ext(target) + ".bak"
	dst := filepath.Join(bkpDir, name)
	if err := os.WriteFile(dst, raw, 0o600); err != nil {
		return "", err
	}
	return dst, nil
}

func findSpec(id string) (agentSpec, bool) {
	for _, sp := range catalog() {
		if sp.id == id {
			return sp, true
		}
	}
	return agentSpec{}, false
}

func readServerEntry(path, format, name string) (string, []string, bool, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", nil, false, err
	}
	if len(strings.TrimSpace(string(raw))) == 0 {
		return "", nil, false, nil
	}

	root := map[string]any{}
	switch format {
	case "json":
		if err := json.Unmarshal(raw, &root); err != nil {
			return "", nil, false, fmt.Errorf("invalid json: %w", err)
		}
		servers, _ := root["mcpServers"].(map[string]any)
		entry, ok := servers[name].(map[string]any)
		if !ok {
			return "", nil, false, nil
		}
		cmd, _ := entry["command"].(string)
		return cmd, toStringSlice(entry["args"]), true, nil

	case "toml":
		if err := toml.Unmarshal(raw, &root); err != nil {
			return "", nil, false, fmt.Errorf("invalid toml: %w", err)
		}
		servers, _ := root["mcp_servers"].(map[string]any)
		entry, ok := servers[name].(map[string]any)
		if !ok {
			return "", nil, false, nil
		}
		cmd, _ := entry["command"].(string)
		return cmd, toStringSlice(entry["args"]), true, nil
	}
	return "", nil, false, nil
}

func upsertJSONServer(path, name, cmd string, args []string) error {
	root := map[string]any{}
	if raw, err := os.ReadFile(path); err == nil && len(strings.TrimSpace(string(raw))) > 0 {
		if err := json.Unmarshal(raw, &root); err != nil {
			return fmt.Errorf("parse %s: %w", path, err)
		}
	}
	servers, _ := root["mcpServers"].(map[string]any)
	if servers == nil {
		servers = map[string]any{}
	}
	servers[name] = map[string]any{
		"command": cmd,
		"args":    args,
	}
	root["mcpServers"] = servers

	out, err := json.MarshalIndent(root, "", "  ")
	if err != nil {
		return err
	}
	out = append(out, '\n')
	return writeAtomic(path, out)
}

func removeJSONServer(path, name string) error {
	raw, err := os.ReadFile(path)
	if err != nil || len(strings.TrimSpace(string(raw))) == 0 {
		return nil
	}
	root := map[string]any{}
	if err := json.Unmarshal(raw, &root); err != nil {
		return err
	}
	servers, _ := root["mcpServers"].(map[string]any)
	if servers == nil {
		return nil
	}
	delete(servers, name)
	root["mcpServers"] = servers
	out, err := json.MarshalIndent(root, "", "  ")
	if err != nil {
		return err
	}
	out = append(out, '\n')
	return writeAtomic(path, out)
}

func upsertTOMLServer(path, name, cmd string, args []string) error {
	root := map[string]any{}
	if raw, err := os.ReadFile(path); err == nil && len(strings.TrimSpace(string(raw))) > 0 {
		if err := toml.Unmarshal(raw, &root); err != nil {
			return fmt.Errorf("parse %s: %w", path, err)
		}
	}
	servers, _ := root["mcp_servers"].(map[string]any)
	if servers == nil {
		servers = map[string]any{}
	}
	servers[name] = map[string]any{
		"command": cmd,
		"args":    args,
	}
	root["mcp_servers"] = servers

	out, err := toml.Marshal(root)
	if err != nil {
		return err
	}
	return writeAtomic(path, out)
}

func removeTOMLServer(path, name string) error {
	raw, err := os.ReadFile(path)
	if err != nil || len(strings.TrimSpace(string(raw))) == 0 {
		return nil
	}
	root := map[string]any{}
	if err := toml.Unmarshal(raw, &root); err != nil {
		return err
	}
	servers, _ := root["mcp_servers"].(map[string]any)
	if servers == nil {
		return nil
	}
	delete(servers, name)
	if len(servers) == 0 {
		delete(root, "mcp_servers")
	} else {
		root["mcp_servers"] = servers
	}
	out, err := toml.Marshal(root)
	if err != nil {
		return err
	}
	return writeAtomic(path, out)
}

func writeAtomic(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	perm := os.FileMode(0o600)
	if runtime.GOOS == "windows" {
		perm = 0o644
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, perm); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func toStringSlice(v any) []string {
	raw, ok := v.([]any)
	if !ok {
		if ss, ok := v.([]string); ok {
			return ss
		}
		return nil
	}
	out := make([]string, 0, len(raw))
	for _, x := range raw {
		if s, ok := x.(string); ok {
			out = append(out, s)
		}
	}
	return out
}
