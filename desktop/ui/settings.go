package ui

import (
	"fmt"
	"time"

	mg "github.com/egoist/mygo/ui"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/agents"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/policy"
)

type settingsState struct {
	agentsDirty   bool
	agents        []agents.Status
	retentionDays int
	lastMsg       string
}

func (a *app) settingsPage(c *mg.Context) {
	p := pal(c)
	s := &a.set

	if a.opt.AgentSetup != nil && (s.agentsDirty || len(s.agents) == 0) {
		s.agentsDirty = false
		s.agents = a.opt.AgentSetup.Find()
	}

	mg.Scroll(c).Grow(1).MinWidth(0).Padding(sp6).Children(func() {
		mg.Column(c).MaxWidth(700).Gap(sp5).Children(func() {
			mg.Text(c, "Settings").FontSize(fsTitle2).FontWeight(fwSemibold).TextColor(p.ink)

			if s.lastMsg != "" {
				mg.Box(c).Padding(sp3).Radius(rControl).Background(p.accentTint).Border(1, p.accent.Alpha(0.35)).Children(func() {
					mg.Text(c, s.lastMsg).FontSize(fsSmall).TextColor(p.ink)
				})
			}

			// 1. Safety & Policy
			mg.Column(c).Padding(sp4).Radius(rCard).Background(p.card).Border(1, p.line).Gap(sp3).Children(func() {
				mg.Text(c, "Safety Policy").FontSize(fsHeadline).FontWeight(fwSemibold).TextColor(p.ink)
				mg.Text(c, "Hard blocks (banking/password apps and password inputs) remain enforced in all modes.").FontSize(fsSmall).TextColor(p.ink2)

				currPreset := a.api.PolicyPreset()
				mg.Row(c).Gap(sp2).Children(func() {
					presets := []struct {
						id    policy.Preset
						label string
					}{
						{policy.PresetPaymentsOnly, "Payments only"},
						{policy.PresetPaymentsMessagesDeletions, "Payments, messages & deletions"},
						{policy.PresetEveryAction, "Every action"},
					}
					for _, item := range presets {
						it := item
						if currPreset == it.id {
							_ = primaryActionButton(c, it.label)
						} else if softButton(c, it.label).Clicked() {
							a.api.SetPolicyPreset(it.id)
							s.lastMsg = "Policy preset switched to " + it.label
						}
					}
				})

				ro := a.api.GlobalReadOnly()
				mg.Row(c).AlignItems(mg.Center).Gap(sp3).Children(func() {
					mg.Text(c, fmt.Sprintf("Global Read-Only Mode: %s", toggleLabel(ro, "ON", "OFF"))).FontSize(fsSmall).TextColor(p.ink)
					mg.Spacer(c)
					btnLabel := toggleLabel(ro, "Disable Read-Only", "Enable Read-Only")
					if softButton(c, btnLabel).Clicked() {
						a.api.SetGlobalReadOnly(!ro)
					}
				})
			})

			// 2. Privacy & Recording
			mg.Column(c).Padding(sp4).Radius(rCard).Background(p.card).Border(1, p.line).Gap(sp3).Children(func() {
				mg.Text(c, "Recording & History Retention").FontSize(fsHeadline).FontWeight(fwSemibold).TextColor(p.ink)
				recOn := a.api.RecordingEnabled()
				mg.Row(c).AlignItems(mg.Center).Gap(sp3).Children(func() {
					mg.Text(c, fmt.Sprintf("fMP4 Task Recording (pauses on locked/blocked/takeover): %s", toggleLabel(recOn, "ON", "OFF"))).FontSize(fsSmall).TextColor(p.ink)
					mg.Spacer(c)
					if softButton(c, toggleLabel(recOn, "Disable Recording", "Enable Recording")).Clicked() {
						a.api.SetRecordingEnabled(!recOn)
					}
				})

				mg.Row(c).AlignItems(mg.Center).Gap(sp2).Children(func() {
					mg.Text(c, fmt.Sprintf("Retention: %d days", s.retentionDays)).FontSize(fsSmall).TextColor(p.ink2)
					for _, days := range []int{7, 30, 90} {
						d := days
						if softButton(c, fmt.Sprintf("%dd", d)).Clicked() {
							s.retentionDays = d
						}
					}
					mg.Spacer(c)
					if st := a.api.History(); st != nil {
						if softButton(c, "Prune older history").Clicked() {
							cutoff := time.Now().AddDate(0, 0, -s.retentionDays)
							n, err := st.PruneOlderThan(cutoff)
							if err != nil {
								s.lastMsg = "Prune failed: " + err.Error()
							} else {
								s.lastMsg = fmt.Sprintf("Pruned %d old task(s)", n)
							}
						}
					}
				})
			})

			// 3. WebMirror & CY-Horizon URLs
			if a.opt.WebMirrorURLs != nil {
				viewURL, ctrlURL := a.opt.WebMirrorURLs()
				if viewURL != "" || ctrlURL != "" {
					mg.Column(c).Padding(sp4).Radius(rCard).Background(p.card).Border(1, p.line).Gap(sp2).Children(func() {
						mg.Text(c, "WebMirror (Loopback / Electron WebContentsView)").FontSize(fsHeadline).FontWeight(fwSemibold).TextColor(p.ink)
						if viewURL != "" {
							mg.Text(c, "View URL: "+viewURL).FontSize(fsCaption).TextColor(p.ink2)
						}
						if ctrlURL != "" {
							mg.Text(c, "Control URL: "+ctrlURL).FontSize(fsCaption).TextColor(p.ink2)
						}
					})
				}
			}

			// 4. One-Click AI Agents
			mg.Column(c).Padding(sp4).Radius(rCard).Background(p.card).Border(1, p.line).Gap(sp3).Children(func() {
				mg.Row(c).AlignItems(mg.Center).Children(func() {
					mg.Text(c, "Connected AI Agents (MCP + Skill)").FontSize(fsHeadline).FontWeight(fwSemibold).TextColor(p.ink)
					mg.Spacer(c)
					if softButton(c, "Rescan").Clicked() {
						s.agentsDirty = true
					}
				})
				if a.opt.AgentSetup == nil {
					mg.Text(c, "Agent setup not configured.").FontSize(fsSmall).TextColor(p.ink3)
					return
				}
				for _, ag := range s.agents {
					agent := ag
					mg.Row(c.Key("agent-"+agent.ID)).Padding(sp2, sp3).Radius(rSmall).Background(p.bg2).AlignItems(mg.Center).Gap(sp3).Children(func() {
						statusDot(c, agentStateColor(p, agent.State))
						mg.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
							mg.Text(c, agent.Name).FontSize(fsBody).FontWeight(fwSemibold).TextColor(p.ink)
							mg.Text(c, agent.SettingsPath).FontSize(fsCaption).TextColor(p.ink3).NoWrap()
						})
						badgeChip(c, agent.State.String(), p.ink2, p.bg)
						if agent.State == agents.Connected {
							if dangerActionButton(c, "Disconnect "+agent.Name).Clicked() {
								if _, err := a.opt.AgentSetup.Disconnect(agent.ID); err != nil {
									s.lastMsg = "Disconnect failed: " + err.Error()
								} else {
									s.lastMsg = "Disconnected " + agent.Name
									s.agentsDirty = true
								}
							}
						} else {
							if primaryActionButton(c, "Connect "+agent.Name).Clicked() {
								if _, err := a.opt.AgentSetup.Connect(agent.ID); err != nil {
									s.lastMsg = "Connect failed: " + err.Error()
								} else {
									s.lastMsg = "Connected " + agent.Name
									s.agentsDirty = true
								}
							}
						}
					})
				}
			})
		})
	})
}

func agentStateColor(p *palette, st agents.State) mg.Color {
	switch st {
	case agents.Connected:
		return p.green
	case agents.Outdated:
		return p.amberDot
	default:
		return p.ink3
	}
}
