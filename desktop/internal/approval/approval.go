// Package approval manages single-use human confirmation gates in both
// local desktop mode and external delegation mode (e.g. CY-Horizon).
package approval

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"sync"
	"time"
)

// Mode determines who renders and resolves approval requests.
type Mode string

const (
	ModeLocal    Mode = "local"    // Resolved by desktop UI / local API
	ModeExternal Mode = "external" // Delegated to CY-Horizon approvals.cjs / IM
)

// Decision is a human answer to an approval prompt.
type Decision string

const (
	DecisionAllowOnce    Decision = "allow_once"
	DecisionAllowForTask Decision = "allow_for_task"
	DecisionDeny         Decision = "deny"
)

// Status describes the result of waiting on an approval request.
type Status string

const (
	StatusApproved  Status = "approved"
	StatusDenied    Status = "denied"
	StatusPending   Status = "pending"
	StatusExpired   Status = "expired"
	StatusWithdrawn Status = "withdrawn"
)

var (
	ErrNotFound = errors.New("approval not found")
	ErrNotOpen  = errors.New("approval is no longer open")
)

// Request describes a risky action awaiting human confirmation.
type Request struct {
	ID             string    `json:"id"`
	SessionID      string    `json:"session_id"`
	DeviceID       string    `json:"device_id"`
	DeviceName     string    `json:"device_name,omitempty"`
	LeaseGen       uint64    `json:"lease_gen"`
	TaskID         string    `json:"task_id,omitempty"`
	TaskName       string    `json:"task_name,omitempty"`
	Tool           string    `json:"tool"`
	Rule           string    `json:"rule"`
	Kind           string    `json:"kind,omitempty"`
	Intent         string    `json:"intent,omitempty"`
	Summary        string    `json:"summary"`
	TargetLabel    string    `json:"target_label,omitempty"`
	ScreenshotJPEG []byte    `json:"screenshot_jpeg,omitempty"`
	ArgsHash       string    `json:"args_hash"`
	CreatedAt      time.Time `json:"created_at"`
	ExpiresAt      time.Time `json:"expires_at"`
}

// Outcome is returned by Request / CheckOrAwait.
type Outcome struct {
	Status     Status   `json:"status"`
	ApprovalID string   `json:"approval_id"`
	Decision   Decision `json:"decision,omitempty"`
	Note       string   `json:"note,omitempty"`
}

// Options configure an approval Center.
type Options struct {
	Mode              Mode
	TTL               time.Duration // Default 60s
	WaitWindow        time.Duration // Default 45s (returns approval_pending before MCP 60s timeout)
	OnExternalRequest func(Request)
	OnChanged         func()
	Now               func() time.Time
}

type entry struct {
	req      Request
	open     bool
	status   Status
	decision Decision
	note     string
	consumed bool
	doneCh   chan struct{}
}

// Center coordinates pending approvals, single-use tickets, and external delegation.
type Center struct {
	mode              Mode
	ttl               time.Duration
	waitWindow        time.Duration
	onExternalRequest func(Request)
	onChanged         func()
	now               func() time.Time

	mu      sync.Mutex
	entries map[string]*entry
}

// NewCenter creates an approval Center.
func NewCenter(opts Options) *Center {
	mode := opts.Mode
	if mode == "" {
		mode = ModeLocal
	}
	ttl := opts.TTL
	if ttl <= 0 {
		ttl = 60 * time.Second
	}
	waitWin := opts.WaitWindow
	if waitWin <= 0 {
		waitWin = 45 * time.Second
	}
	nowFn := opts.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	return &Center{
		mode:              mode,
		ttl:               ttl,
		waitWindow:        waitWin,
		onExternalRequest: opts.OnExternalRequest,
		onChanged:         opts.OnChanged,
		now:               nowFn,
		entries:           make(map[string]*entry),
	}
}

// Mode returns the center's approval mode.
func (c *Center) Mode() Mode { return c.mode }

// OpenRequests returns all currently open approval requests.
func (c *Center) OpenRequests() []Request {
	c.mu.Lock()
	c.expireLocked()
	var out []Request
	for _, e := range c.entries {
		if e.open {
			out = append(out, e.req)
		}
	}
	c.mu.Unlock()
	return out
}

// Request opens a new approval (or resumes an existing approvalID if non-empty)
// and waits up to WaitWindow for a human decision.
func (c *Center) Request(ctx context.Context, approvalID string, req Request) Outcome {
	if approvalID != "" {
		return c.awaitExisting(ctx, approvalID, req)
	}

	now := c.now()
	if req.ID == "" {
		req.ID = "ap_" + randomHex(6)
	}
	req.CreatedAt = now
	req.ExpiresAt = now.Add(c.ttl)

	ent := &entry{
		req:    req,
		open:   true,
		status: StatusPending,
		doneCh: make(chan struct{}),
	}

	c.mu.Lock()
	c.expireLocked()
	c.entries[req.ID] = ent
	c.mu.Unlock()

	if c.mode == ModeExternal && c.onExternalRequest != nil {
		c.onExternalRequest(req)
	}
	if c.onChanged != nil {
		c.onChanged()
	}

	return c.waitOnEntry(ctx, ent)
}

func (c *Center) awaitExisting(ctx context.Context, approvalID string, req Request) Outcome {
	c.mu.Lock()
	c.expireLocked()
	ent, ok := c.entries[approvalID]
	if !ok {
		c.mu.Unlock()
		return Outcome{Status: StatusExpired, ApprovalID: approvalID, Note: "unknown or expired approval_id"}
	}
	if ent.req.SessionID != req.SessionID ||
		ent.req.DeviceID != req.DeviceID ||
		ent.req.Tool != req.Tool ||
		ent.req.ArgsHash != req.ArgsHash ||
		ent.req.LeaseGen != req.LeaseGen {
		c.mu.Unlock()
		return Outcome{Status: StatusDenied, ApprovalID: approvalID, Note: "approval_id does not match this call"}
	}
	if ent.consumed {
		c.mu.Unlock()
		return Outcome{Status: StatusExpired, ApprovalID: approvalID, Note: "approval_id was already consumed"}
	}
	if !ent.open {
		out := Outcome{
			Status:     ent.status,
			ApprovalID: ent.req.ID,
			Decision:   ent.decision,
			Note:       ent.note,
		}
		if ent.status == StatusApproved {
			ent.consumed = true
		}
		c.mu.Unlock()
		return out
	}
	c.mu.Unlock()

	return c.waitOnEntry(ctx, ent)
}

func (c *Center) waitOnEntry(ctx context.Context, ent *entry) Outcome {
	remainingTTL := time.Until(ent.req.ExpiresAt)
	if remainingTTL <= 0 {
		c.mu.Lock()
		c.expireLocked()
		c.mu.Unlock()
		return Outcome{Status: StatusExpired, ApprovalID: ent.req.ID}
	}
	waitFor := min(c.waitWindow, remainingTTL)
	timer := time.NewTimer(waitFor)
	defer timer.Stop()

	select {
	case <-ent.doneCh:
		c.mu.Lock()
		defer c.mu.Unlock()
		out := Outcome{
			Status:     ent.status,
			ApprovalID: ent.req.ID,
			Decision:   ent.decision,
			Note:       ent.note,
		}
		if ent.status == StatusApproved && !ent.consumed {
			ent.consumed = true
		}
		return out
	case <-timer.C:
		c.mu.Lock()
		c.expireLocked()
		open := ent.open
		st := ent.status
		dec := ent.decision
		note := ent.note
		if !open && st == StatusApproved && !ent.consumed {
			ent.consumed = true
		}
		c.mu.Unlock()
		if !open {
			return Outcome{Status: st, ApprovalID: ent.req.ID, Decision: dec, Note: note}
		}
		return Outcome{Status: StatusPending, ApprovalID: ent.req.ID}
	case <-ctx.Done():
		return Outcome{Status: StatusWithdrawn, ApprovalID: ent.req.ID, Note: ctx.Err().Error()}
	}
}

// Decide resolves an open approval. Only the first decision wins.
func (c *Center) Decide(id string, d Decision, note string) (Request, error) {
	c.mu.Lock()
	c.expireLocked()
	ent, ok := c.entries[id]
	if !ok {
		c.mu.Unlock()
		return Request{}, ErrNotFound
	}
	if !ent.open {
		c.mu.Unlock()
		return Request{}, fmt.Errorf("%w: already %s", ErrNotOpen, ent.status)
	}
	ent.open = false
	ent.decision = d
	ent.note = note
	if d == DecisionAllowOnce || d == DecisionAllowForTask {
		ent.status = StatusApproved
	} else {
		ent.status = StatusDenied
	}
	close(ent.doneCh)
	req := ent.req
	c.mu.Unlock()

	if c.onChanged != nil {
		c.onChanged()
	}
	return req, nil
}

// WithdrawSession cancels all open approvals belonging to sessionID.
func (c *Center) WithdrawSession(sessionID string) {
	c.mu.Lock()
	changed := false
	for _, ent := range c.entries {
		if ent.open && ent.req.SessionID == sessionID {
			ent.open = false
			ent.status = StatusWithdrawn
			ent.note = "session closed"
			close(ent.doneCh)
			changed = true
		}
	}
	c.mu.Unlock()
	if changed && c.onChanged != nil {
		c.onChanged()
	}
}

func (c *Center) expireLocked() {
	now := c.now()
	for id, ent := range c.entries {
		if ent.open && !now.Before(ent.req.ExpiresAt) {
			ent.open = false
			ent.status = StatusExpired
			ent.note = "timed out"
			close(ent.doneCh)
		}
		// Garbage-collect old finished entries after 10 minutes.
		if !ent.open && now.Sub(ent.req.ExpiresAt) > 10*time.Minute {
			delete(c.entries, id)
		}
	}
}

func randomHex(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}
