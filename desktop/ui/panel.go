package ui

import (
	"fmt"

	mg "github.com/egoist/mygo/ui"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/approval"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
)

func (a *app) rightPanel(c *mg.Context) {
	p := pal(c)
	mg.Column(c).Width(rightPanelWidth).Shrink(0).Background(p.wing).
		BorderWidth(0, 0, 0, 1).BorderColor(p.line).
		Padding(sp4, sp3).Gap(sp4).Children(func() {
		mg.Scroll(c).Grow(1).MinHeight(0).Gap(sp4).Children(func() {
			a.needsSection(c)
			a.tasksSection(c)
		})
	})
}

func (a *app) needsSection(c *mg.Context) {
	p := pal(c)
	asks := a.openApprovals()
	mg.Column(c).Gap(sp2).Children(func() {
		mg.Row(c).AlignItems(mg.Center).Gap(sp2).Children(func() {
			mg.Text(c, "Needs you").FontSize(fsHeadline).FontWeight(fwSemibold).TextColor(p.ink)
			if len(asks) > 0 {
				badgeChip(c, fmt.Sprintf("%d", len(asks)), p.amber, p.amberTint)
			}
		})
		if len(asks) == 0 {
			mg.Box(c).Padding(sp3).Radius(rCard).Background(p.card).Border(1, p.line).Children(func() {
				mg.Text(c, "No approvals waiting right now.").FontSize(fsSmall).TextColor(p.ink3)
			})
			return
		}
		for _, n := range asks {
			need := n
			a.approvalCard(c, need)
		}
	})
}

func (a *app) approvalCard(c *mg.Context, n gateway.NeedView) {
	p := pal(c)
	card := mg.Column(c.Key("need-"+n.ID)).Padding(sp3).Radius(rCard).Background(p.card).Border(1, p.amberDot.Alpha(0.45)).Gap(sp2)
	card.Children(func() {
		mg.Row(c).AlignItems(mg.Center).Gap(sp2).Children(func() {
			statusDot(c, p.amberDot)
			mg.Text(c, n.DeviceName).FontSize(fsSmall).FontWeight(fwSemibold).TextColor(p.ink)
			mg.Spacer(c)
			if n.Rule != "" {
				badgeChip(c, n.Rule, p.amber, p.amberTint)
			}
		})

		mg.Text(c, n.Summary).FontSize(fsBody).FontWeight(fwMedium).TextColor(p.ink)
		if n.TargetLabel != "" {
			mg.Text(c, "Target: "+n.TargetLabel).FontSize(fsCaption).TextColor(p.ink2)
		}
		if bm := a.shots[n.ID]; bm != nil {
			mg.Box(c).MaxHeight(140).Radius(rSmall).Background(p.phone).Center().Children(func() {
				mg.Image(c, bm).MaxHeight(140)
			})
		}

		noting := a.noting[n.ID]
		if noting {
			noteVal := a.notes[n.ID]
			agentLabel := n.AgentName
			if agentLabel == "" {
				agentLabel = "Agent"
			}
			mg.TextInput(c.Key("note-input-"+n.ID), &noteVal).Placeholder("Note for " + agentLabel)
			a.notes[n.ID] = noteVal
		}

		mg.Row(c).Gap(sp2).AlignItems(mg.Center).Children(func() {
			if primaryActionButton(c, "Allow").Clicked() {
				id, note := n.ID, a.notes[n.ID]
				a.callAsync(func() error { return a.api.Decide(id, approval.DecisionAllowOnce, note) }, "Allow")
			}
			if softButton(c, "Allow for task").Clicked() {
				id, note := n.ID, a.notes[n.ID]
				a.callAsync(func() error { return a.api.Decide(id, approval.DecisionAllowForTask, note) }, "Allow for task")
			}
			if dangerActionButton(c, "Deny").Clicked() {
				id, note := n.ID, a.notes[n.ID]
				a.callAsync(func() error { return a.api.Decide(id, approval.DecisionDeny, note) }, "Deny")
			}
		})
		if softButton(c, toggleLabel(noting, "Hide note", "Add note")).Clicked() {
			a.noting[n.ID] = !noting
		}
	})
}

func (a *app) tasksSection(c *mg.Context) {
	p := pal(c)
	mg.Column(c).Gap(sp2).Children(func() {
		mg.Row(c).AlignItems(mg.Center).Gap(sp2).Children(func() {
			mg.Text(c, "Tasks").FontSize(fsHeadline).FontWeight(fwSemibold).TextColor(p.ink)
			if len(a.tasks) > 0 {
				badgeChip(c, fmt.Sprintf("%d", len(a.tasks)), p.ink2, p.bg3)
			}
		})
		if len(a.tasks) == 0 {
			mg.Box(c).Padding(sp3).Radius(rCard).Background(p.card).Border(1, p.line).Children(func() {
				mg.Text(c, "Agent tasks on connected phones will appear here.").FontSize(fsSmall).TextColor(p.ink3)
			})
			return
		}
		for _, t := range a.tasks {
			tv := t
			mg.Column(c.Key("task-"+tv.ID)).Padding(sp3).Radius(rCard).Background(p.card).Border(1, p.line).Gap(sp1).Children(func() {
				mg.Row(c).AlignItems(mg.Center).Gap(sp2).Children(func() {
					mg.Text(c, tv.AgentName).FontSize(fsSmall).FontWeight(fwSemibold).TextColor(p.ink)
					mg.Spacer(c)
					badgeChip(c, tv.Status, p.ink2, p.bg3)
				})
				mg.Text(c, tv.Name).FontSize(fsSmall).TextColor(p.ink2)
				mg.Text(c, fmt.Sprintf("%d step(s)", tv.Steps)).FontSize(fsCaption).TextColor(p.ink3)
				if tv.Status == "running" || tv.Status == "paused" {
					mg.Row(c).Gap(sp2).Padding(sp1, 0, 0, 0).Children(func() {
						devID := tv.DeviceID
						if softButton(c, "Take over").Clicked() {
							a.callAsync(func() error { return a.api.TakeOver(devID) }, "Take over")
						}
						if dangerActionButton(c, "Stop").Clicked() {
							a.callAsync(func() error { return a.api.Stop(devID) }, "Stop task")
						}
					})
				}
			})
		}
	})
}

func (a *app) panelView(c *mg.Context) {
	p := applyTheme(c)
	asks := a.openApprovals()
	mg.Column(c).Fill().Padding(sp3).Radius(rSheet).Background(p.card).Border(1, p.line2).Gap(sp2).Children(func() {
		if len(asks) == 0 {
			mg.Text(c, "No pending approvals").FontSize(fsSmall).TextColor(p.ink3)
			return
		}
		n := asks[0]
		mg.Row(c).AlignItems(mg.Center).Gap(sp2).Children(func() {
			statusDot(c, p.amberDot)
			mg.Text(c, "Needs you · "+n.DeviceName).FontSize(fsSmall).FontWeight(fwSemibold).TextColor(p.ink)
			mg.Spacer(c)
			if softButton(c, "Open App").Clicked() {
				a.showMain()
				a.page = pagePhones
			}
		})
		a.approvalCard(c, n)
	})
}

func toggleLabel(on bool, trueLbl, falseLbl string) string {
	if on {
		return trueLbl
	}
	return falseLbl
}
