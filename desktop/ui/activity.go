package ui

import (
	"bytes"
	"fmt"
	"image"
	_ "image/jpeg"
	_ "image/png"

	mg "github.com/egoist/mygo/ui"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/history"
)

type activityState struct {
	dirty        bool
	tasks        []history.TaskRecord
	selectedID   string
	detail       *history.TaskDetail
	mediaBitmaps map[string]*mg.Bitmap
	lastExport   string
}

func (a *app) activityPage(c *mg.Context) {
	p := pal(c)
	s := &a.act
	st := a.api.History()

	if st == nil {
		mg.Column(c).Grow(1).Center().Gap(sp2).Padding(sp6).Children(func() {
			mg.Text(c, "Activity history unavailable").FontSize(fsTitle3).FontWeight(fwSemibold).TextColor(p.ink)
			mg.Text(c, "Start with persistent data dir enabled to store SQLite task history and exports.").FontSize(fsSmall).TextColor(p.ink2)
		})
		return
	}

	if s.dirty || len(s.tasks) == 0 && s.selectedID == "" {
		s.dirty = false
		if list, err := st.ListTasks(100); err == nil {
			s.tasks = list
			if s.selectedID == "" && len(list) > 0 {
				s.selectedID = list[0].ID
			}
			if s.selectedID != "" {
				if det, err := st.GetTask(s.selectedID); err == nil {
					s.detail = &det
				}
			}
		}
	}

	mg.Column(c).Grow(1).MinWidth(0).Padding(sp5).Gap(sp4).Children(func() {
		mg.Row(c).AlignItems(mg.Center).Gap(sp3).Children(func() {
			mg.Text(c, "Activity History").FontSize(fsTitle2).FontWeight(fwSemibold).TextColor(p.ink)
			mg.Spacer(c)
			if softButton(c, "Refresh").Clicked() {
				s.dirty = true
			}
			if primaryActionButton(c, "Export HTML / JSON").Clicked() {
				var res history.ExportResult
				var err error
				if s.selectedID != "" {
					res, err = st.ExportTask(s.selectedID, a.opt.ExportDir)
				} else {
					res, err = st.ExportRecent(a.opt.ExportDir, 50)
				}
				if err != nil {
					a.toasts = append(a.toasts, "Export failed: "+err.Error())
				} else {
					s.lastExport = res.HTMLPath
					a.toasts = append(a.toasts, "Exported: "+res.HTMLPath)
				}
			}
		})

		if s.lastExport != "" {
			mg.Box(c).Padding(sp2, sp3).Radius(rSmall).Background(p.accentTint).Children(func() {
				mg.Text(c, "Last export: "+s.lastExport).FontSize(fsCaption).TextColor(p.accent)
			})
		}

		if len(s.tasks) == 0 {
			mg.Column(c).Grow(1).Center().Gap(sp2).Children(func() {
				mg.Text(c, "No recorded tasks yet").FontSize(fsHeadline).FontWeight(fwSemibold).TextColor(p.ink2)
				mg.Text(c, "Run an agent session via MCP or CY-Horizon Sidecar to see step timelines here.").FontSize(fsSmall).TextColor(p.ink3)
			})
			return
		}

		mg.Row(c).Grow(1).MinHeight(0).Gap(sp4).AlignItems(mg.Stretch).Children(func() {
			// Task list column.
			mg.Scroll(c).Width(280).Shrink(0).Padding(sp2).Radius(rCard).Background(p.bg2).Border(1, p.line).Gap(sp1).Children(func() {
				for _, t := range s.tasks {
					tr := t
					on := tr.ID == s.selectedID
					row := navButton(c, "hist-"+tr.ID, on, func() {
						mg.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
							mg.Row(c).AlignItems(mg.Center).Gap(sp1).Children(func() {
								mg.Text(c, tr.Title).FontSize(fsSmall).FontWeight(fwSemibold).TextColor(p.ink).NoWrap()
								mg.Spacer(c)
								badgeChip(c, tr.Status, p.ink2, p.bg)
							})
							mg.Text(c, fmt.Sprintf("%s · %s · %d steps", tr.Agent, tr.DeviceName, tr.StepCount)).FontSize(fsCaption).TextColor(p.ink3).NoWrap()
						})
					})
					if row.Clicked() {
						s.selectedID = tr.ID
						if det, err := st.GetTask(tr.ID); err == nil {
							s.detail = &det
						}
					}
				}
			})

			// Timeline column.
			mg.Scroll(c).Grow(1).MinWidth(0).Padding(sp4).Radius(rCard).Background(p.card).Border(1, p.line).Gap(sp3).Children(func() {
				if s.detail == nil {
					mg.Text(c, "Select a task to inspect steps and approvals.").FontSize(fsBody).TextColor(p.ink3)
					return
				}
				d := s.detail
				mg.Column(c).Gap(sp1).Children(func() {
					mg.Text(c, d.Task.Title).FontSize(fsTitle3).FontWeight(fwSemibold).TextColor(p.ink)
					mg.Text(c, fmt.Sprintf("Agent: %s · Device: %s · Status: %s", d.Task.Agent, d.Task.DeviceName, d.Task.Status)).FontSize(fsSmall).TextColor(p.ink2)
					if d.Recording != nil {
						badgeChip(c, fmt.Sprintf("Recorded fMP4: %s (%dx%d, %d ms)", d.Recording.Codec, d.Recording.Width, d.Recording.Height, d.Recording.DurationMS), p.green, p.bg2)
					}
				})

				for _, ap := range d.Approvals {
					mg.Box(c).Padding(sp2, sp3).Radius(rSmall).Background(p.amberTint).Border(1, p.amberDot.Alpha(0.35)).Children(func() {
						mg.Text(c, fmt.Sprintf("Approval (%s): %s -> %s", ap.Rule, ap.Summary, ap.Decision)).FontSize(fsSmall).TextColor(p.ink)
					})
				}

				for _, step := range d.Steps {
					stepCopy := step
					mg.Column(c).Padding(sp3).Radius(rSmall).Background(p.bg2).Border(1, p.line).Gap(sp2).Children(func() {
						mg.Row(c).Gap(sp2).AlignItems(mg.Center).Children(func() {
							mg.Text(c, fmt.Sprintf("#%d %s", stepCopy.Idx, stepCopy.Tool)).FontSize(fsSmall).FontWeight(fwSemibold).TextColor(p.accent)
							badgeChip(c, stepCopy.Status, p.ink2, p.bg)
							mg.Spacer(c)
							mg.Text(c, fmt.Sprintf("%d ms", stepCopy.ElapsedMS)).FontSize(fsCaption).TextColor(p.ink3)
						})
						if stepCopy.Args != "" {
							mg.Text(c, "Args: "+stepCopy.Args).FontSize(fsCaption).TextColor(p.ink2)
						}
						if stepCopy.BeforeMedia != "" || stepCopy.AfterMedia != "" {
							mg.Row(c).Gap(sp3).Children(func() {
								if bm := a.loadMediaBitmap(st, stepCopy.BeforeMedia); bm != nil {
									mg.Image(c, bm).MaxHeight(110)
								}
								if bm := a.loadMediaBitmap(st, stepCopy.AfterMedia); bm != nil {
									mg.Image(c, bm).MaxHeight(110)
								}
							})
						}
					})
				}
			})
		})
	})
}

func (a *app) loadMediaBitmap(st *history.Store, id string) *mg.Bitmap {
	if id == "" {
		return nil
	}
	if bm, ok := a.act.mediaBitmaps[id]; ok {
		return bm
	}
	raw, err := st.ReadMedia(id)
	if err != nil {
		return nil
	}
	img, _, err := image.Decode(bytes.NewReader(raw))
	if err != nil {
		return nil
	}
	bm := mg.NewBitmap(img)
	a.act.mediaBitmaps[id] = bm
	return bm
}
