package loopctrl

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
)

// PairEvent represents one JSON line emitted by `loopctrl-pair --json`.
type PairEvent struct {
	Type     string          `json:"type,omitempty"`
	OK       *bool           `json:"ok,omitempty"`
	TimedOut bool            `json:"timedOut,omitempty"`
	Error    string          `json:"error,omitempty"`
	Device   json.RawMessage `json:"device,omitempty"`
	UDID     string          `json:"udid,omitempty"`
	Detail   string          `json:"detail,omitempty"`
}

// PairCLI wraps the Rust `loopctrl-pair` CLI (pair/crates/cli) for one-time
// iOS 16–26 USB pairing and DDI pairingFile.plist delivery.
type PairCLI struct {
	Binary string
}

// NewPairCLI returns a PairCLI targeting `loopctrl-pair` or custom binary path.
func NewPairCLI(binary string) *PairCLI {
	if binary == "" {
		binary = "loopctrl-pair"
	}
	return &PairCLI{Binary: binary}
}

// Pair streams `loopctrl-pair pair --json` events into onEvent.
func (p *PairCLI) Pair(ctx context.Context, udid string, mock bool, onEvent func(PairEvent)) error {
	args := []string{"pair", "--json"}
	if udid != "" {
		args = append(args, "--udid", udid)
	}
	if mock {
		args = append(args, "--mock")
	}
	cmd := exec.CommandContext(ctx, p.Binary, args...)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("start %s: %w", p.Binary, err)
	}
	scanner := bufio.NewScanner(stdout)
	scanner.Buffer(make([]byte, 0, 64*1024), 1<<20)
	var lastErr string
	for scanner.Scan() {
		line := scanner.Bytes()
		var ev PairEvent
		if json.Unmarshal(line, &ev) == nil {
			if ev.Error != "" {
				lastErr = ev.Error
			}
			if onEvent != nil {
				onEvent(ev)
			}
		}
	}
	if err := cmd.Wait(); err != nil {
		if lastErr != "" {
			return errors.New(lastErr)
		}
		return err
	}
	return nil
}

// Devices runs `loopctrl-pair devices --json` and returns raw device entries.
func (p *PairCLI) Devices(ctx context.Context, mock bool) (json.RawMessage, error) {
	args := []string{"devices", "--json"}
	if mock {
		args = append(args, "--mock")
	}
	out, err := exec.CommandContext(ctx, p.Binary, args...).Output()
	if err != nil {
		return nil, err
	}
	return json.RawMessage(out), nil
}
