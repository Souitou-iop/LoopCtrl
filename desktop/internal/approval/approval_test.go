package approval

import (
	"context"
	"errors"
	"sync/atomic"
	"testing"
	"time"
)

func TestApprovalPendingDecideBetweenCallsAndDoubleDecide(t *testing.T) {
	c := NewCenter(Options{
		Mode:       ModeLocal,
		TTL:        2 * time.Second,
		WaitWindow: 60 * time.Millisecond,
	})

	req := Request{
		SessionID: "sess-1",
		DeviceID:  "dev-1",
		LeaseGen:  1,
		Tool:      "phone_tap",
		Rule:      "payment",
		Summary:   "Pay $12.80",
		ArgsHash:  "hash-1",
	}

	out1 := c.Request(context.Background(), "", req)
	if out1.Status != StatusPending || out1.ApprovalID == "" {
		t.Fatalf("expected StatusPending, got %+v", out1)
	}

	if _, err := c.Decide(out1.ApprovalID, DecisionAllowOnce, "ok"); err != nil {
		t.Fatalf("Decide failed: %v", err)
	}
	// Second decide must fail with ErrNotOpen.
	if _, err := c.Decide(out1.ApprovalID, DecisionDeny, "too late"); !errors.Is(err, ErrNotOpen) {
		t.Fatalf("expected ErrNotOpen on second decide, got %v", err)
	}

	// Retry with approval_id must immediately return StatusApproved and consume ticket.
	out2 := c.Request(context.Background(), out1.ApprovalID, req)
	if out2.Status != StatusApproved || out2.Decision != DecisionAllowOnce {
		t.Fatalf("expected StatusApproved on retry, got %+v", out2)
	}

	// Reusing the same approval_id a second time must fail.
	out3 := c.Request(context.Background(), out1.ApprovalID, req)
	if out3.Status != StatusExpired {
		t.Fatalf("expected StatusExpired on reused approval_id, got %+v", out3)
	}
}

func TestExternalDelegationModeAndWithdraw(t *testing.T) {
	var externalCalls atomic.Int32
	var c *Center
	c = NewCenter(Options{
		Mode:       ModeExternal,
		TTL:        2 * time.Second,
		WaitWindow: 300 * time.Millisecond,
		OnExternalRequest: func(r Request) {
			externalCalls.Add(1)
			go func() {
				time.Sleep(20 * time.Millisecond)
				_, _ = c.Decide(r.ID, DecisionDeny, "boss rejected on WeChat")
			}()
		},
	})

	out := c.Request(context.Background(), "", Request{
		SessionID: "sess-ext",
		DeviceID:  "dev-1",
		LeaseGen:  2,
		Tool:      "phone_tap",
		Rule:      "send_message",
		ArgsHash:  "h",
	})
	if externalCalls.Load() != 1 {
		t.Fatalf("expected external callback once, got %d", externalCalls.Load())
	}
	if out.Status != StatusDenied || out.Note != "boss rejected on WeChat" {
		t.Fatalf("unexpected external outcome: %+v", out)
	}
}

func TestWithdrawSessionAndExpiry(t *testing.T) {
	c := NewCenter(Options{
		TTL:        80 * time.Millisecond,
		WaitWindow: 500 * time.Millisecond,
	})

	done := make(chan Outcome, 1)
	go func() {
		done <- c.Request(context.Background(), "", Request{
			SessionID: "sess-w",
			DeviceID:  "dev-1",
			LeaseGen:  1,
			Tool:      "phone_tap",
			ArgsHash:  "x",
		})
	}()

	time.Sleep(20 * time.Millisecond)
	c.WithdrawSession("sess-w")
	out := <-done
	if out.Status != StatusWithdrawn {
		t.Fatalf("expected StatusWithdrawn, got %+v", out)
	}

	// Expiry test.
	out2 := c.Request(context.Background(), "", Request{
		SessionID: "sess-exp",
		DeviceID:  "dev-1",
		LeaseGen:  1,
		Tool:      "phone_tap",
		ArgsHash:  "y",
	})
	if out2.Status != StatusExpired {
		t.Fatalf("expected StatusExpired after TTL, got %+v", out2)
	}
}
