package history

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"html/template"
	"os"
	"path/filepath"
	"time"
)

// ExportResult names the generated standalone report files.
type ExportResult struct {
	HTMLPath string `json:"html_path"`
	JSONPath string `json:"json_path"`
}

type exportedTask struct {
	Detail    TaskDetail     `json:"detail"`
	StepMedia []stepMediaURI `json:"-"`
}

type stepMediaURI struct {
	BeforeDataURI template.URL
	AfterDataURI  template.URL
}

// ExportTask writes self-contained HTML and JSON reports for taskID under outDir.
func (s *Store) ExportTask(taskID, outDir string) (ExportResult, error) {
	detail, err := s.GetTask(taskID)
	if err != nil {
		return ExportResult{}, err
	}
	return s.writeExport([]TaskDetail{detail}, outDir, "loopctrl-"+sanitizeName(taskID))
}

// ExportRecent writes self-contained HTML and JSON reports for up to limit recent tasks.
func (s *Store) ExportRecent(outDir string, limit int) (ExportResult, error) {
	tasks, err := s.ListTasks(limit)
	if err != nil {
		return ExportResult{}, err
	}
	details := make([]TaskDetail, 0, len(tasks))
	for _, t := range tasks {
		d, err := s.GetTask(t.ID)
		if err == nil {
			details = append(details, d)
		}
	}
	stamp := time.Now().Format("20060102-150405")
	return s.writeExport(details, outDir, "loopctrl-activity-"+stamp)
}

func (s *Store) writeExport(details []TaskDetail, outDir, baseName string) (ExportResult, error) {
	if outDir == "" {
		outDir = filepath.Join(s.dir, "exports")
	}
	if err := os.MkdirAll(outDir, 0o700); err != nil {
		return ExportResult{}, fmt.Errorf("create export dir: %w", err)
	}

	jsonPath := filepath.Join(outDir, baseName+".json")
	htmlPath := filepath.Join(outDir, baseName+".html")

	jsonData, err := json.MarshalIndent(map[string]any{
		"exported_at": time.Now().UTC(),
		"tasks":       details,
	}, "", "  ")
	if err != nil {
		return ExportResult{}, err
	}
	if err := os.WriteFile(jsonPath, jsonData, 0o600); err != nil {
		return ExportResult{}, fmt.Errorf("write json export: %w", err)
	}

	viewTasks := make([]exportedTask, 0, len(details))
	for _, d := range details {
		et := exportedTask{
			Detail:    d,
			StepMedia: make([]stepMediaURI, len(d.Steps)),
		}
		for i, st := range d.Steps {
			if st.BeforeMedia != "" {
				if raw, err := s.ReadMedia(st.BeforeMedia); err == nil {
					et.StepMedia[i].BeforeDataURI = template.URL("data:image/jpeg;base64," + base64.StdEncoding.EncodeToString(raw))
				}
			}
			if st.AfterMedia != "" {
				if raw, err := s.ReadMedia(st.AfterMedia); err == nil {
					et.StepMedia[i].AfterDataURI = template.URL("data:image/jpeg;base64," + base64.StdEncoding.EncodeToString(raw))
				}
			}
		}
		viewTasks = append(viewTasks, et)
	}

	f, err := os.OpenFile(htmlPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return ExportResult{}, fmt.Errorf("create html export: %w", err)
	}
	defer f.Close()

	model := struct {
		ExportedAt string
		Tasks      []exportedTask
	}{
		ExportedAt: time.Now().Format("2006-01-02 15:04:05 MST"),
		Tasks:      viewTasks,
	}
	if err := exportHTMLTmpl.Execute(f, model); err != nil {
		return ExportResult{}, fmt.Errorf("render html export: %w", err)
	}

	return ExportResult{
		HTMLPath: htmlPath,
		JSONPath: jsonPath,
	}, nil
}

func sanitizeName(s string) string {
	var b []byte
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' {
			b = append(b, c)
		} else {
			b = append(b, '_')
		}
	}
	if len(b) == 0 {
		return "report"
	}
	return string(b)
}

var exportHTMLTmpl = template.Must(template.New("report").Funcs(template.FuncMap{
	"fmtTime": func(t time.Time) string {
		if t.IsZero() {
			return "-"
		}
		return t.Format("2006-01-02 15:04:05")
	},
	"stepMedia": func(items []stepMediaURI, idx int) stepMediaURI {
		if idx < 0 || idx >= len(items) {
			return stepMediaURI{}
		}
		return items[idx]
	},
}).Parse(`<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>LoopCtrl Desktop Activity Report</title>
<style>
  :root { color-scheme: light dark; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; }
  body { margin: 0; padding: 24px; background: #0f1115; color: #e8ecf1; line-height: 1.5; }
  .wrap { max-width: 980px; margin: 0 auto; }
  header { margin-bottom: 24px; border-bottom: 1px solid #272d38; padding-bottom: 12px; }
  h1 { font-size: 20px; margin: 0 0 4px; }
  .meta { color: #94a0b8; font-size: 13px; }
  .task { background: #161a22; border: 1px solid #272d38; border-radius: 12px; padding: 18px; margin-bottom: 20px; }
  .task-head { display: flex; justify-content: space-between; align-items: baseline; gap: 12px; flex-wrap: wrap; }
  .task-title { font-size: 16px; font-weight: 600; }
  .badge { font-size: 12px; padding: 2px 8px; border-radius: 999px; background: #263042; color: #b7ccf7; }
  .step { border-top: 1px solid #232834; padding-top: 12px; margin-top: 12px; }
  .step-head { display: flex; gap: 10px; align-items: center; font-size: 13px; }
  .tool { font-weight: 600; color: #8ab4f8; }
  pre { background: #0d1016; border: 1px solid #232834; border-radius: 8px; padding: 10px; font-size: 12px; overflow-x: auto; white-space: pre-wrap; }
  .shots { display: flex; gap: 12px; flex-wrap: wrap; margin-top: 8px; }
  .shot img { max-height: 220px; border-radius: 8px; border: 1px solid #2b3240; background: #000; }
  .shot-lbl { font-size: 11px; color: #94a0b8; margin-bottom: 4px; }
  .approval { margin-top: 8px; padding: 8px 12px; border-radius: 8px; background: #1f2430; border-left: 3px solid #f59e0b; font-size: 13px; }
  .rec { margin-top: 10px; font-size: 13px; color: #a7f3d0; }
</style>
</head>
<body>
<div class="wrap">
  <header>
    <h1>LoopCtrl Desktop Activity Report</h1>
    <div class="meta">Exported: {{.ExportedAt}} · Tasks: {{len .Tasks}}</div>
  </header>
  {{range .Tasks}}
  {{$media := .StepMedia}}
  <section class="task">
    <div class="task-head">
      <div class="task-title">{{.Detail.Task.Title}}</div>
      <span class="badge">{{.Detail.Task.Status}} · {{.Detail.Task.DeviceName}} · {{.Detail.Task.Agent}}</span>
    </div>
    <div class="meta">Task ID: {{.Detail.Task.ID}} · Started: {{fmtTime .Detail.Task.StartedAt}} · Ended: {{fmtTime .Detail.Task.EndedAt}} · Steps: {{.Detail.Task.StepCount}} · Approvals: {{.Detail.Task.ApprovalCount}}</div>
    {{if .Detail.Task.Summary}}<p>{{.Detail.Task.Summary}}</p>{{end}}
    {{if .Detail.Recording}}
    <div class="rec">Recording: {{.Detail.Recording.Codec}} {{.Detail.Recording.Width}}x{{.Detail.Recording.Height}} ({{.Detail.Recording.DurationMS}} ms) · File: <code>{{.Detail.Recording.Path}}</code></div>
    {{end}}
    {{range .Detail.Approvals}}
    <div class="approval">
      <strong>Approval ({{.Rule}})</strong>: {{.Summary}} — Decision: <code>{{.Decision}}</code> {{if .Note}}({{.Note}}){{end}}
    </div>
    {{end}}
    {{range $i, $st := .Detail.Steps}}
    {{$m := stepMedia $media $i}}
    <div class="step">
      <div class="step-head">
        <span>#{{$st.Idx}}</span>
        <span class="tool">{{$st.Tool}}</span>
        <span class="badge">{{$st.Status}}</span>
        <span class="meta">{{$st.ElapsedMS}} ms</span>
      </div>
      {{if $st.Note}}<div class="meta">Note: {{$st.Note}}</div>{{end}}
      {{if $st.ScreenText}}<pre>{{$st.ScreenText}}</pre>{{end}}
      {{if or $m.BeforeDataURI $m.AfterDataURI}}
      <div class="shots">
        {{if $m.BeforeDataURI}}<div class="shot"><div class="shot-lbl">Before</div><img src="{{$m.BeforeDataURI}}" alt="Before screenshot"></div>{{end}}
        {{if $m.AfterDataURI}}<div class="shot"><div class="shot-lbl">After</div><img src="{{$m.AfterDataURI}}" alt="After screenshot"></div>{{end}}
      </div>
      {{end}}
    </div>
    {{end}}
  </section>
  {{end}}
</div>
</body>
</html>
`))
