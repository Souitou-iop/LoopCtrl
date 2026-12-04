package history

import (
	"encoding/json"
	"errors"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
)

func TestStoreCRUDMaskingPruneAndExport(t *testing.T) {
	dir := t.TempDir()
	st, err := Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	if err := st.UpsertDevice(driver.Info{
		ID:        "iphone-1",
		Platform:  driver.PlatformIOS,
		Name:      "Sales Phone",
		Model:     "iPhone17,1",
		OSVersion: "27.1",
		Transport: driver.TransportUSB,
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.StartSession("sess-1", "Claude Code"); err != nil {
		t.Fatal(err)
	}

	now := time.Now()
	if err := st.StartTask(TaskRecord{
		ID:         "task-1",
		SessionID:  "sess-1",
		DeviceID:   "iphone-1",
		DeviceName: "Sales Phone",
		Agent:      "Claude Code",
		Title:      "Send quote on WhatsApp",
		Status:     "running",
		StartedAt:  now,
	}); err != nil {
		t.Fatal(err)
	}

	jpegA := []byte{0xff, 0xd8, 0xff, 0xd9, 0x01}
	jpegB := []byte{0xff, 0xd8, 0xff, 0xd9, 0x02}
	if err := st.RecordStep(StepRecord{
		TaskID:     "task-1",
		Idx:        1,
		Tool:       "phone_type",
		Args:       `{"text":"hi"}`,
		Status:     "settled",
		ScreenText: "Verification code is 948271 for login",
		StartedAt:  now,
		ElapsedMS:  35,
	}, jpegA, jpegB, false); err != nil {
		t.Fatal(err)
	}

	// Sensitive step: screenshots must NOT be stored, OTP must be redacted.
	secretJPEG := []byte{0xff, 0xd8, 0xff, 0xd9, 0x99}
	if err := st.RecordStep(StepRecord{
		TaskID:     "task-1",
		Idx:        2,
		Tool:       "phone_tap",
		Args:       `{"ref":4}`,
		Status:     "blocked_by_policy",
		ScreenText: "Bank PIN 482910",
		StartedAt:  now,
		ElapsedMS:  12,
	}, secretJPEG, secretJPEG, true); err != nil {
		t.Fatal(err)
	}

	if err := st.RecordApproval(ApprovalRecord{
		ID:        "ap-1",
		TaskID:    "task-1",
		DeviceID:  "iphone-1",
		Rule:      "send_message",
		Title:     "Send quote",
		Summary:   "Send WhatsApp message to Acme GmbH",
		CreatedAt: now,
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.UpdateApprovalDecision("ap-1", "allow_once", "looks good", now.Add(time.Second)); err != nil {
		t.Fatal(err)
	}

	if err := st.FinishTask("task-1", "done", "Quote sent"); err != nil {
		t.Fatal(err)
	}

	detail, err := st.GetTask("task-1")
	if err != nil {
		t.Fatal(err)
	}
	if detail.Task.StepCount != 2 || detail.Task.ApprovalCount != 1 {
		t.Fatalf("unexpected counts: %+v", detail.Task)
	}
	if strings.Contains(detail.Steps[0].ScreenText, "948271") {
		t.Fatalf("expected OTP masked, got %q", detail.Steps[0].ScreenText)
	}
	if detail.Steps[0].BeforeMedia == "" || detail.Steps[0].AfterMedia == "" {
		t.Fatalf("expected media saved for non-sensitive step")
	}
	if detail.Steps[1].BeforeMedia != "" || detail.Steps[1].AfterMedia != "" {
		t.Fatalf("sensitive step must not store screenshots")
	}
	if raw, err := st.ReadMedia(detail.Steps[0].BeforeMedia); err != nil || len(raw) != len(jpegA) {
		t.Fatalf("ReadMedia failed: err=%v len=%d", err, len(raw))
	}

	// Export HTML & JSON and inspect contents.
	expOut := t.TempDir()
	exp, err := st.ExportTask("task-1", expOut)
	if err != nil {
		t.Fatal(err)
	}
	htmlRaw, err := os.ReadFile(exp.HTMLPath)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(htmlRaw), "Send quote on WhatsApp") || !strings.Contains(string(htmlRaw), "data:image/jpeg;base64,") {
		t.Fatalf("HTML export missing expected content")
	}
	jsonRaw, err := os.ReadFile(exp.JSONPath)
	if err != nil {
		t.Fatal(err)
	}
	var parsed map[string]any
	if err := json.Unmarshal(jsonRaw, &parsed); err != nil {
		t.Fatalf("invalid JSON export: %v", err)
	}

	// Crash recovery marks lingering running task as stopped.
	if err := st.StartTask(TaskRecord{
		ID:        "task-crashed",
		SessionID: "sess-1",
		DeviceID:  "iphone-1",
		Title:     "Interrupted task",
		Status:    "running",
		StartedAt: now.Add(-48 * time.Hour),
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.EndUnfinished("stopped"); err != nil {
		t.Fatal(err)
	}
	crashed, err := st.GetTask("task-crashed")
	if err != nil {
		t.Fatal(err)
	}
	if crashed.Task.Status != "stopped" {
		t.Fatalf("expected interrupted task marked stopped, got %q", crashed.Task.Status)
	}

	// Prune old task (48h old) while retaining task-1 (now).
	pruned, err := st.PruneOlderThan(now.Add(-24 * time.Hour))
	if err != nil {
		t.Fatal(err)
	}
	if pruned != 1 {
		t.Fatalf("expected 1 pruned task, got %d", pruned)
	}
	if _, err := st.GetTask("task-crashed"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected task-crashed deleted, got %v", err)
	}

	// Prune everything older than future timestamp and confirm orphan media is removed.
	mediaID := detail.Steps[0].BeforeMedia
	pruned2, err := st.PruneOlderThan(now.Add(time.Hour))
	if err != nil {
		t.Fatal(err)
	}
	if pruned2 != 1 {
		t.Fatalf("expected remaining task pruned, got %d", pruned2)
	}
	if _, err := st.ReadMedia(mediaID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected orphan media deleted on prune, got %v", err)
	}
}
