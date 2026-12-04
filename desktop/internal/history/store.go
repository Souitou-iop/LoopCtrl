// Package history persists LoopCtrl Desktop task timelines, before/after
// screenshots, human approval logs, and recording metadata in a pure-Go SQLite
// database (modernc.org/sqlite). Sensitive OTP codes and blocked-app visuals
// are scrubbed before touching disk.
package history

import (
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	_ "modernc.org/sqlite"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

const schema = `
CREATE TABLE IF NOT EXISTS devices (
	id         TEXT PRIMARY KEY,
	platform   TEXT NOT NULL DEFAULT '',
	name       TEXT NOT NULL DEFAULT '',
	model      TEXT NOT NULL DEFAULT '',
	os_version TEXT NOT NULL DEFAULT '',
	transport  TEXT NOT NULL DEFAULT '',
	last_seen  INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS sessions (
	id         TEXT PRIMARY KEY,
	agent      TEXT NOT NULL DEFAULT '',
	started_at INTEGER NOT NULL,
	ended_at   INTEGER NOT NULL DEFAULT 0,
	end_reason TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS tasks (
	id             TEXT PRIMARY KEY,
	session_id     TEXT NOT NULL DEFAULT '',
	device_id      TEXT NOT NULL DEFAULT '',
	device_name    TEXT NOT NULL DEFAULT '',
	agent          TEXT NOT NULL DEFAULT '',
	title          TEXT NOT NULL DEFAULT '',
	status         TEXT NOT NULL DEFAULT 'running',
	summary        TEXT NOT NULL DEFAULT '',
	started_at     INTEGER NOT NULL,
	ended_at       INTEGER NOT NULL DEFAULT 0,
	step_count     INTEGER NOT NULL DEFAULT 0,
	approval_count INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_tasks_started ON tasks(started_at DESC);

CREATE TABLE IF NOT EXISTS steps (
	task_id      TEXT NOT NULL,
	idx          INTEGER NOT NULL,
	tool         TEXT NOT NULL DEFAULT '',
	args         TEXT NOT NULL DEFAULT '{}',
	status       TEXT NOT NULL DEFAULT '',
	note         TEXT NOT NULL DEFAULT '',
	screen_text  TEXT NOT NULL DEFAULT '',
	before_media TEXT NOT NULL DEFAULT '',
	after_media  TEXT NOT NULL DEFAULT '',
	started_at   INTEGER NOT NULL,
	elapsed_ms   INTEGER NOT NULL DEFAULT 0,
	PRIMARY KEY (task_id, idx)
);

CREATE TABLE IF NOT EXISTS approvals (
	id         TEXT PRIMARY KEY,
	task_id    TEXT NOT NULL DEFAULT '',
	device_id  TEXT NOT NULL DEFAULT '',
	rule       TEXT NOT NULL DEFAULT '',
	title      TEXT NOT NULL DEFAULT '',
	summary    TEXT NOT NULL DEFAULT '',
	decision   TEXT NOT NULL DEFAULT '',
	note       TEXT NOT NULL DEFAULT '',
	created_at INTEGER NOT NULL,
	decided_at INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_approvals_task ON approvals(task_id);

CREATE TABLE IF NOT EXISTS media (
	id         TEXT PRIMARY KEY,
	kind       TEXT NOT NULL,
	path       TEXT NOT NULL,
	size       INTEGER NOT NULL DEFAULT 0,
	hash       TEXT NOT NULL DEFAULT '',
	created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS recordings (
	task_id     TEXT PRIMARY KEY,
	path        TEXT NOT NULL,
	codec       TEXT NOT NULL DEFAULT '',
	width       INTEGER NOT NULL DEFAULT 0,
	height      INTEGER NOT NULL DEFAULT 0,
	duration_ms INTEGER NOT NULL DEFAULT 0,
	size        INTEGER NOT NULL DEFAULT 0,
	started_at  INTEGER NOT NULL
);
`

// ErrNotFound indicates a requested task or media item does not exist.
var ErrNotFound = errors.New("history item not found")

// TaskRecord mirrors a row in the tasks table.
type TaskRecord struct {
	ID            string    `json:"id"`
	SessionID     string    `json:"session_id"`
	DeviceID      string    `json:"device_id"`
	DeviceName    string    `json:"device_name"`
	Agent         string    `json:"agent"`
	Title         string    `json:"title"`
	Status        string    `json:"status"`
	Summary       string    `json:"summary,omitempty"`
	StartedAt     time.Time `json:"started_at"`
	EndedAt       time.Time `json:"ended_at,omitzero"`
	StepCount     int       `json:"step_count"`
	ApprovalCount int       `json:"approval_count"`
}

// StepRecord mirrors a row in the steps table.
type StepRecord struct {
	TaskID      string    `json:"task_id"`
	Idx         int       `json:"idx"`
	Tool        string    `json:"tool"`
	Args        string    `json:"args"`
	Status      string    `json:"status"`
	Note        string    `json:"note,omitempty"`
	ScreenText  string    `json:"screen_text,omitempty"`
	BeforeMedia string    `json:"before_media,omitempty"`
	AfterMedia  string    `json:"after_media,omitempty"`
	StartedAt   time.Time `json:"started_at"`
	ElapsedMS   int64     `json:"elapsed_ms"`
}

// ApprovalRecord mirrors a row in the approvals table.
type ApprovalRecord struct {
	ID        string    `json:"id"`
	TaskID    string    `json:"task_id"`
	DeviceID  string    `json:"device_id"`
	Rule      string    `json:"rule"`
	Title     string    `json:"title"`
	Summary   string    `json:"summary"`
	Decision  string    `json:"decision,omitempty"`
	Note      string    `json:"note,omitempty"`
	CreatedAt time.Time `json:"created_at"`
	DecidedAt time.Time `json:"decided_at,omitzero"`
}

// RecordingRecord mirrors a row in the recordings table.
type RecordingRecord struct {
	TaskID     string    `json:"task_id"`
	Path       string    `json:"path"`
	Codec      string    `json:"codec"`
	Width      int       `json:"width"`
	Height     int       `json:"height"`
	DurationMS int64     `json:"duration_ms"`
	Size       int64     `json:"size"`
	StartedAt  time.Time `json:"started_at"`
}

// TaskDetail bundles a task with its steps, approvals, and optional video recording.
type TaskDetail struct {
	Task      TaskRecord       `json:"task"`
	Steps     []StepRecord     `json:"steps"`
	Approvals []ApprovalRecord `json:"approvals"`
	Recording *RecordingRecord `json:"recording,omitempty"`
}

// Store owns the SQLite history database and media/recording folders.
type Store struct {
	mu     sync.Mutex
	db     *sql.DB
	dir    string
	media  string
	recDir string
	closed bool
}

// Open initializes or opens the SQLite history store under dir.
func Open(dir string) (*Store, error) {
	if strings.TrimSpace(dir) == "" {
		return nil, errors.New("history dir is required")
	}
	mediaDir := filepath.Join(dir, "media")
	recDir := filepath.Join(dir, "recordings")
	if err := os.MkdirAll(mediaDir, 0o700); err != nil {
		return nil, fmt.Errorf("create media dir: %w", err)
	}
	if err := os.MkdirAll(recDir, 0o700); err != nil {
		return nil, fmt.Errorf("create recordings dir: %w", err)
	}

	dbPath := filepath.Join(dir, "history.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		return nil, fmt.Errorf("open sqlite: %w", err)
	}
	db.SetMaxOpenConns(1)

	for _, pragma := range []string{
		"PRAGMA journal_mode=WAL;",
		"PRAGMA busy_timeout=5000;",
		"PRAGMA foreign_keys=ON;",
	} {
		if _, err := db.Exec(pragma); err != nil {
			_ = db.Close()
			return nil, fmt.Errorf("sqlite %s: %w", pragma, err)
		}
	}
	if _, err := db.Exec(schema); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("init schema: %w", err)
	}
	return &Store{
		db:     db,
		dir:    dir,
		media:  mediaDir,
		recDir: recDir,
	}, nil
}

// Dir returns the store root directory.
func (s *Store) Dir() string { return s.dir }

// RecordingsDir returns the directory where task recordings are stored.
func (s *Store) RecordingsDir() string { return s.recDir }

// Close closes the underlying SQLite connection.
func (s *Store) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.db == nil {
		return nil
	}
	s.closed = true
	return s.db.Close()
}

// UpsertDevice stores or updates known metadata about a discovered device.
func (s *Store) UpsertDevice(info driver.Info) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}
	_, err := s.db.Exec(
		`INSERT INTO devices (id, platform, name, model, os_version, transport, last_seen)
		 VALUES (?, ?, ?, ?, ?, ?, ?)
		 ON CONFLICT(id) DO UPDATE SET
			platform=excluded.platform,
			name=excluded.name,
			model=excluded.model,
			os_version=excluded.os_version,
			transport=excluded.transport,
			last_seen=excluded.last_seen`,
		info.ID, string(info.Platform), info.Name, info.Model, info.OSVersion, string(info.Transport), time.Now().UnixMilli(),
	)
	return err
}

// StartSession records the beginning of an agent MCP session.
func (s *Store) StartSession(id, agent string) error {
	if id == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}
	_, err := s.db.Exec(
		`INSERT OR IGNORE INTO sessions (id, agent, started_at) VALUES (?, ?, ?)`,
		id, agent, time.Now().UnixMilli(),
	)
	return err
}

// EndSession marks a session as closed with an optional end reason.
func (s *Store) EndSession(id, reason string) error {
	if id == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}
	_, err := s.db.Exec(
		`UPDATE sessions SET ended_at=?, end_reason=? WHERE id=? AND ended_at=0`,
		time.Now().UnixMilli(), reason, id,
	)
	return err
}

// StartTask inserts a newly leased task.
func (s *Store) StartTask(rec TaskRecord) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}
	started := rec.StartedAt
	if started.IsZero() {
		started = time.Now()
	}
	status := rec.Status
	if status == "" {
		status = "running"
	}
	_, err := s.db.Exec(
		`INSERT OR REPLACE INTO tasks (id, session_id, device_id, device_name, agent, title, status, summary, started_at, ended_at, step_count, approval_count)
		 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		rec.ID, rec.SessionID, rec.DeviceID, rec.DeviceName, rec.Agent, rec.Title, status, rec.Summary,
		started.UnixMilli(), millisOrZero(rec.EndedAt), rec.StepCount, rec.ApprovalCount,
	)
	return err
}

// FinishTask marks an active task as completed/stopped/released.
func (s *Store) FinishTask(taskID, status, summary string) error {
	if taskID == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}
	if status == "" {
		status = "done"
	}
	_, err := s.db.Exec(
		`UPDATE tasks SET status=?, summary=CASE WHEN ?<>'' THEN ? ELSE summary END, ended_at=? WHERE id=?`,
		status, summary, summary, time.Now().UnixMilli(), taskID,
	)
	return err
}

// EndUnfinished marks lingering "running" or "paused" tasks as ended on restart.
func (s *Store) EndUnfinished(reason string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}
	if reason == "" {
		reason = "stopped"
	}
	now := time.Now().UnixMilli()
	if _, err := s.db.Exec(
		`UPDATE tasks SET status=?, summary=CASE WHEN summary='' THEN 'Interrupted on restart' ELSE summary END, ended_at=? WHERE ended_at=0 OR status IN ('running', 'paused')`,
		reason, now,
	); err != nil {
		return err
	}
	_, err := s.db.Exec(
		`UPDATE sessions SET ended_at=?, end_reason=CASE WHEN end_reason='' THEN ? ELSE end_reason END WHERE ended_at=0`,
		now, reason,
	)
	return err
}

// RecordStep persists one action step and optional before/after JPEGs.
// When sensitive is true (blocked app or sensitive text field), images are never
// written to disk and screen text is scrubbed for one-time codes.
func (s *Store) RecordStep(rec StepRecord, beforeJPEG, afterJPEG []byte, sensitive bool) error {
	if rec.TaskID == "" {
		return errors.New("task_id is required")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}

	screenText := screen.MaskSensitiveText(rec.ScreenText)
	note := screen.MaskSensitiveText(rec.Note)
	beforeID := rec.BeforeMedia
	afterID := rec.AfterMedia

	if !sensitive {
		if len(beforeJPEG) > 0 && beforeID == "" {
			id, err := s.saveMediaLocked("before", beforeJPEG)
			if err != nil {
				return err
			}
			beforeID = id
		}
		if len(afterJPEG) > 0 && afterID == "" {
			id, err := s.saveMediaLocked("after", afterJPEG)
			if err != nil {
				return err
			}
			afterID = id
		}
	} else {
		beforeID = ""
		afterID = ""
	}

	started := rec.StartedAt
	if started.IsZero() {
		started = time.Now()
	}

	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	if _, err := tx.Exec(
		`INSERT OR REPLACE INTO steps (task_id, idx, tool, args, status, note, screen_text, before_media, after_media, started_at, elapsed_ms)
		 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		rec.TaskID, rec.Idx, rec.Tool, rec.Args, rec.Status, note, screenText, beforeID, afterID, started.UnixMilli(), rec.ElapsedMS,
	); err != nil {
		return err
	}
	if _, err := tx.Exec(
		`UPDATE tasks SET step_count=(SELECT COUNT(*) FROM steps WHERE task_id=?) WHERE id=?`,
		rec.TaskID, rec.TaskID,
	); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) saveMediaLocked(kind string, data []byte) (string, error) {
	sum := sha256.Sum256(data)
	hashHex := hex.EncodeToString(sum[:])
	id := "med_" + hashHex[:24]
	relPath := filepath.Join("media", id+".jpg")
	absPath := filepath.Join(s.dir, relPath)

	if _, err := os.Stat(absPath); errors.Is(err, os.ErrNotExist) {
		if err := os.WriteFile(absPath, data, 0o600); err != nil {
			return "", fmt.Errorf("write media %s: %w", id, err)
		}
	}
	if _, err := s.db.Exec(
		`INSERT OR IGNORE INTO media (id, kind, path, size, hash, created_at) VALUES (?, ?, ?, ?, ?, ?)`,
		id, kind, relPath, len(data), hashHex, time.Now().UnixMilli(),
	); err != nil {
		return "", err
	}
	return id, nil
}

// ReadMedia loads raw image bytes for a recorded media ID.
func (s *Store) ReadMedia(mediaID string) ([]byte, error) {
	if mediaID == "" || strings.ContainsAny(mediaID, `/\`) || strings.Contains(mediaID, "..") {
		return nil, ErrNotFound
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil, ErrNotFound
	}
	var relPath string
	err := s.db.QueryRow(`SELECT path FROM media WHERE id=?`, mediaID).Scan(&relPath)
	s.mu.Unlock()
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	absPath := filepath.Clean(filepath.Join(s.dir, relPath))
	cleanMedia := filepath.Clean(s.media) + string(os.PathSeparator)
	if !strings.HasPrefix(absPath, cleanMedia) {
		return nil, ErrNotFound
	}
	data, err := os.ReadFile(absPath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, ErrNotFound
		}
		return nil, err
	}
	return data, nil
}

// RecordApproval records an approval request associated with a task.
func (s *Store) RecordApproval(rec ApprovalRecord) error {
	if rec.ID == "" {
		return errors.New("approval id is required")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}
	created := rec.CreatedAt
	if created.IsZero() {
		created = time.Now()
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	if _, err := tx.Exec(
		`INSERT OR REPLACE INTO approvals (id, task_id, device_id, rule, title, summary, decision, note, created_at, decided_at)
		 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		rec.ID, rec.TaskID, rec.DeviceID, rec.Rule, rec.Title, screen.MaskSensitiveText(rec.Summary),
		rec.Decision, screen.MaskSensitiveText(rec.Note), created.UnixMilli(), millisOrZero(rec.DecidedAt),
	); err != nil {
		return err
	}
	if rec.TaskID != "" {
		if _, err := tx.Exec(
			`UPDATE tasks SET approval_count=(SELECT COUNT(*) FROM approvals WHERE task_id=?) WHERE id=?`,
			rec.TaskID, rec.TaskID,
		); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// UpdateApprovalDecision records the human decision on a previously stored approval.
func (s *Store) UpdateApprovalDecision(id, decision, note string, decidedAt time.Time) error {
	if id == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}
	if decidedAt.IsZero() {
		decidedAt = time.Now()
	}
	_, err := s.db.Exec(
		`UPDATE approvals SET decision=?, note=?, decided_at=? WHERE id=?`,
		decision, screen.MaskSensitiveText(note), decidedAt.UnixMilli(), id,
	)
	return err
}

// RecordVideo stores metadata for a task's fragmented MP4 recording.
func (s *Store) RecordVideo(rec RecordingRecord) error {
	if rec.TaskID == "" || rec.Path == "" {
		return errors.New("task_id and path are required")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil
	}
	started := rec.StartedAt
	if started.IsZero() {
		started = time.Now()
	}
	_, err := s.db.Exec(
		`INSERT OR REPLACE INTO recordings (task_id, path, codec, width, height, duration_ms, size, started_at)
		 VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
		rec.TaskID, rec.Path, rec.Codec, rec.Width, rec.Height, rec.DurationMS, rec.Size, started.UnixMilli(),
	)
	return err
}

// ListTasks returns up to limit recent tasks ordered newest-first.
func (s *Store) ListTasks(limit int) ([]TaskRecord, error) {
	if limit <= 0 {
		limit = 50
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return nil, nil
	}
	rows, err := s.db.Query(
		`SELECT id, session_id, device_id, device_name, agent, title, status, summary, started_at, ended_at, step_count, approval_count
		 FROM tasks ORDER BY started_at DESC LIMIT ?`,
		limit,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []TaskRecord
	for rows.Next() {
		var r TaskRecord
		var startMS, endMS int64
		if err := rows.Scan(
			&r.ID, &r.SessionID, &r.DeviceID, &r.DeviceName, &r.Agent, &r.Title,
			&r.Status, &r.Summary, &startMS, &endMS, &r.StepCount, &r.ApprovalCount,
		); err != nil {
			return nil, err
		}
		r.StartedAt = timeFromMillis(startMS)
		r.EndedAt = timeFromMillis(endMS)
		out = append(out, r)
	}
	return out, rows.Err()
}

// GetTask loads the full timeline for taskID.
func (s *Store) GetTask(taskID string) (TaskDetail, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return TaskDetail{}, ErrNotFound
	}

	var d TaskDetail
	var startMS, endMS int64
	err := s.db.QueryRow(
		`SELECT id, session_id, device_id, device_name, agent, title, status, summary, started_at, ended_at, step_count, approval_count
		 FROM tasks WHERE id=?`,
		taskID,
	).Scan(
		&d.Task.ID, &d.Task.SessionID, &d.Task.DeviceID, &d.Task.DeviceName, &d.Task.Agent, &d.Task.Title,
		&d.Task.Status, &d.Task.Summary, &startMS, &endMS, &d.Task.StepCount, &d.Task.ApprovalCount,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return TaskDetail{}, ErrNotFound
	}
	if err != nil {
		return TaskDetail{}, err
	}
	d.Task.StartedAt = timeFromMillis(startMS)
	d.Task.EndedAt = timeFromMillis(endMS)

	stepRows, err := s.db.Query(
		`SELECT task_id, idx, tool, args, status, note, screen_text, before_media, after_media, started_at, elapsed_ms
		 FROM steps WHERE task_id=? ORDER BY idx ASC`,
		taskID,
	)
	if err != nil {
		return TaskDetail{}, err
	}
	for stepRows.Next() {
		var st StepRecord
		var sMS int64
		if err := stepRows.Scan(
			&st.TaskID, &st.Idx, &st.Tool, &st.Args, &st.Status, &st.Note,
			&st.ScreenText, &st.BeforeMedia, &st.AfterMedia, &sMS, &st.ElapsedMS,
		); err != nil {
			_ = stepRows.Close()
			return TaskDetail{}, err
		}
		st.StartedAt = timeFromMillis(sMS)
		d.Steps = append(d.Steps, st)
	}
	if err := stepRows.Close(); err != nil {
		return TaskDetail{}, err
	}

	appRows, err := s.db.Query(
		`SELECT id, task_id, device_id, rule, title, summary, decision, note, created_at, decided_at
		 FROM approvals WHERE task_id=? ORDER BY created_at ASC`,
		taskID,
	)
	if err != nil {
		return TaskDetail{}, err
	}
	for appRows.Next() {
		var ap ApprovalRecord
		var cMS, dMS int64
		if err := appRows.Scan(
			&ap.ID, &ap.TaskID, &ap.DeviceID, &ap.Rule, &ap.Title,
			&ap.Summary, &ap.Decision, &ap.Note, &cMS, &dMS,
		); err != nil {
			_ = appRows.Close()
			return TaskDetail{}, err
		}
		ap.CreatedAt = timeFromMillis(cMS)
		ap.DecidedAt = timeFromMillis(dMS)
		d.Approvals = append(d.Approvals, ap)
	}
	if err := appRows.Close(); err != nil {
		return TaskDetail{}, err
	}

	var rec RecordingRecord
	var rStart int64
	err = s.db.QueryRow(
		`SELECT task_id, path, codec, width, height, duration_ms, size, started_at FROM recordings WHERE task_id=?`,
		taskID,
	).Scan(&rec.TaskID, &rec.Path, &rec.Codec, &rec.Width, &rec.Height, &rec.DurationMS, &rec.Size, &rStart)
	if err == nil {
		rec.StartedAt = timeFromMillis(rStart)
		d.Recording = &rec
	} else if !errors.Is(err, sql.ErrNoRows) {
		return TaskDetail{}, err
	}

	return d, nil
}

// PruneOlderThan removes finished tasks started before cutoff along with their
// steps, approvals, unreferenced media files, and video recordings.
func (s *Store) PruneOlderThan(cutoff time.Time) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return 0, nil
	}

	cutMS := cutoff.UnixMilli()
	rows, err := s.db.Query(`SELECT id FROM tasks WHERE started_at < ? AND status <> 'running'`, cutMS)
	if err != nil {
		return 0, err
	}
	var taskIDs []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			_ = rows.Close()
			return 0, err
		}
		taskIDs = append(taskIDs, id)
	}
	_ = rows.Close()
	if len(taskIDs) == 0 {
		return 0, nil
	}

	var recFiles []string
	var orphanMedia []string

	tx, err := s.db.Begin()
	if err != nil {
		return 0, err
	}
	defer func() { _ = tx.Rollback() }()

	for _, tid := range taskIDs {
		var recPath string
		if err := tx.QueryRow(`SELECT path FROM recordings WHERE task_id=?`, tid).Scan(&recPath); err == nil && recPath != "" {
			recFiles = append(recFiles, recPath)
		}
		if _, err := tx.Exec(`DELETE FROM recordings WHERE task_id=?`, tid); err != nil {
			return 0, err
		}
		if _, err := tx.Exec(`DELETE FROM approvals WHERE task_id=?`, tid); err != nil {
			return 0, err
		}
		if _, err := tx.Exec(`DELETE FROM steps WHERE task_id=?`, tid); err != nil {
			return 0, err
		}
		if _, err := tx.Exec(`DELETE FROM tasks WHERE id=?`, tid); err != nil {
			return 0, err
		}
	}

	mRows, err := tx.Query(
		`SELECT id, path FROM media
		 WHERE id NOT IN (SELECT before_media FROM steps WHERE before_media <> '')
		   AND id NOT IN (SELECT after_media FROM steps WHERE after_media <> '')`,
	)
	if err != nil {
		return 0, err
	}
	var orphanIDs []string
	for mRows.Next() {
		var id, rel string
		if err := mRows.Scan(&id, &rel); err != nil {
			_ = mRows.Close()
			return 0, err
		}
		orphanIDs = append(orphanIDs, id)
		orphanMedia = append(orphanMedia, filepath.Join(s.dir, rel))
	}
	_ = mRows.Close()

	for _, mid := range orphanIDs {
		if _, err := tx.Exec(`DELETE FROM media WHERE id=?`, mid); err != nil {
			return 0, err
		}
	}

	if err := tx.Commit(); err != nil {
		return 0, err
	}

	for _, p := range recFiles {
		_ = os.Remove(p)
	}
	for _, p := range orphanMedia {
		_ = os.Remove(p)
	}
	return len(taskIDs), nil
}

func millisOrZero(t time.Time) int64 {
	if t.IsZero() {
		return 0
	}
	return t.UnixMilli()
}

func timeFromMillis(ms int64) time.Time {
	if ms <= 0 {
		return time.Time{}
	}
	return time.UnixMilli(ms)
}
