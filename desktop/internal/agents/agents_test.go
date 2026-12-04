package agents

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/pelletier/go-toml/v2"
)

func TestSetupFindConnectOutdatedAndDisconnect(t *testing.T) {
	home := t.TempDir()
	data := t.TempDir()
	exePath := filepath.Join(t.TempDir(), "loopctrl-desktop")

	// Seed existing Claude & Codex configs with unrelated keys to verify preservation + backup.
	claudeCfg := filepath.Join(home, ".claude.json")
	if err := os.WriteFile(claudeCfg, []byte(`{"theme":"dark","mcpServers":{"other":{"command":"echo"}}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	codexDir := filepath.Join(home, ".codex")
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatal(err)
	}
	codexCfg := filepath.Join(codexDir, "config.toml")
	if err := os.WriteFile(codexCfg, []byte("model = \"gpt-5\"\n[mcp_servers.existing]\ncommand = \"foo\"\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	s := &Setup{
		Env: Env{
			Home:       home,
			Executable: exePath,
			DataDir:    data,
			LookPath: func(bin string) (string, error) {
				if bin == "claude" || bin == "codex" {
					return "/usr/local/bin/" + bin, nil
				}
				return "", os.ErrNotExist
			},
		},
	}

	statuses := s.Find()
	if len(statuses) != 4 {
		t.Fatalf("expected 4 agents, got %d", len(statuses))
	}

	// Connect all 4 agents cleanly.
	for _, id := range []string{"claude-code", "codex", "cursor", "gemini"} {
		res, err := s.Connect(id)
		if err != nil {
			t.Fatalf("Connect %s failed: %v", id, err)
		}
		if res.SettingsPath == "" {
			t.Fatalf("expected SettingsPath for %s", id)
		}
		if id == "claude-code" || id == "codex" {
			if len(res.Backups) != 1 {
				t.Fatalf("expected backup created for %s, got %+v", id, res.Backups)
			}
		}
	}

	// Verify unrelated keys preserved in Claude JSON.
	rawClaude, _ := os.ReadFile(claudeCfg)
	var parsedClaude map[string]any
	if err := json.Unmarshal(rawClaude, &parsedClaude); err != nil {
		t.Fatal(err)
	}
	if parsedClaude["theme"] != "dark" {
		t.Fatalf("lost unrelated key in .claude.json: %v", parsedClaude)
	}
	cServers := parsedClaude["mcpServers"].(map[string]any)
	if _, ok := cServers["other"]; !ok {
		t.Fatalf("lost existing mcpServers.other: %v", cServers)
	}

	// Verify unrelated keys preserved in Codex TOML.
	rawCodex, _ := os.ReadFile(codexCfg)
	var parsedCodex map[string]any
	if err := toml.Unmarshal(rawCodex, &parsedCodex); err != nil {
		t.Fatal(err)
	}
	if parsedCodex["model"] != "gpt-5" {
		t.Fatalf("lost unrelated key in config.toml: %v", parsedCodex)
	}
	tServers := parsedCodex["mcp_servers"].(map[string]any)
	if _, ok := tServers["existing"]; !ok || tServers["loopctrl"] == nil {
		t.Fatalf("unexpected codex mcp_servers: %v", tServers)
	}

	// Verify Connected state across all 4 agents.
	for _, st := range s.Find() {
		if st.State != Connected {
			t.Fatalf("expected %s Connected, got %v (problem=%s)", st.ID, st.State, st.Problem)
		}
	}

	// Move binary -> Find reports Outdated.
	s.Env.Executable = filepath.Join(t.TempDir(), "moved-loopctrl-desktop")
	for _, st := range s.Find() {
		if st.State != Outdated {
			t.Fatalf("expected %s Outdated after binary move, got %v", st.ID, st.State)
		}
	}
	s.Env.Executable = exePath

	// Disconnect Claude & Codex and confirm unrelated keys remain untouched while skill is removed.
	for _, id := range []string{"claude-code", "codex"} {
		res, err := s.Disconnect(id)
		if err != nil {
			t.Fatalf("Disconnect %s: %v", id, err)
		}
		if res.SkillPath != "" {
			if _, err := os.Stat(res.SkillPath); !os.IsNotExist(err) {
				t.Fatalf("expected skill removed at %s", res.SkillPath)
			}
		}
	}
	afterClaude, _ := os.ReadFile(claudeCfg)
	if !strings.Contains(string(afterClaude), `"other"`) || strings.Contains(string(afterClaude), `"loopctrl"`) {
		t.Fatalf("unexpected .claude.json after disconnect: %s", afterClaude)
	}
}
