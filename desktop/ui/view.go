package ui

import (
	"fmt"

	mg "github.com/egoist/mygo/ui"
)

func (a *app) view(c *mg.Context) {
	p := applyTheme(c)
	a.unseen = c.WindowHidden()

	for _, msg := range a.toasts {
		c.Toast(msg)
	}
	a.toasts = nil

	if c.Shortcut(mg.Cmd, mg.KeyW) && a.main != nil && !a.opt.NoTray {
		a.main.Hide()
	}

	mg.Row(c).Fill().AlignItems(mg.Stretch).Background(p.bg).Children(func() {
		a.sidebar(c)
		mg.Column(c).Grow(1).MinWidth(0).Background(p.bg).Children(func() {
			switch a.page {
			case pageAddPhone:
				a.addPhonePage(c)
			case pageActivity:
				a.activityPage(c)
			case pageSettings:
				a.settingsPage(c)
			default:
				a.phonesPage(c)
			}
		})
	})

	a.sweepMirrors()
}

func (a *app) sidebar(c *mg.Context) {
	p := pal(c)
	mg.Column(c).Width(sidebarWidth).Shrink(0).Background(p.wing).
		BorderWidth(0, 1, 0, 0).BorderColor(p.line).
		Padding(sp4, sp3, sp3, sp3).Gap(sp2).Children(func() {
		mg.Row(c).Height(34).AlignItems(mg.Center).Gap(sp2).Padding(0, sp1).Children(func() {
			mg.Text(c, "LoopCtrl Desktop").FontSize(fsHeadline).FontWeight(fwSemibold).TextColor(p.ink)
		})

		mg.Text(c, "PHONES").FontSize(11).FontWeight(fwSemibold).TextColor(p.ink3).Padding(sp2, sp2, sp1, sp2)

		if len(a.devices) >= 2 {
			active := a.page == pagePhones && a.sel == allPhones
			row := navButton(c, "nav-all-phones", active, func() {
				statusDot(c, p.accent)
				mg.Text(c, fmt.Sprintf("All phones (%d)", len(a.devices))).FontSize(fsSmall).FontWeight(fwMedium).TextColor(p.ink)
			})
			if row.Clicked() {
				a.page = pagePhones
				a.sel = allPhones
			}
		}

		mg.Scroll(c).Grow(1).MinHeight(0).Gap(2).Children(func() {
			for _, d := range a.devices {
				dev := d
				active := a.page == pagePhones && a.sel == dev.Info.ID
				row := navButton(c, "dev-"+dev.Info.ID, active, func() {
					statusDot(c, statusColor(p, dev.Status))
					mg.Column(c).Grow(1).MinWidth(0).Gap(1).Children(func() {
						mg.Row(c).Gap(sp1).AlignItems(mg.Center).Children(func() {
							mg.Text(c, dev.Info.Name).FontSize(fsSmall).FontWeight(fwMedium).TextColor(p.ink).NoWrap()
							mg.Spacer(c)
							badgeChip(c, transportBadge(dev.Info.Transport), p.ink2, p.bg3)
						})
						mg.Text(c, dev.StatusLine).FontSize(fsCaption).TextColor(p.ink3).NoWrap()
					})
				})
				if row.Clicked() {
					a.page = pagePhones
					a.sel = dev.Info.ID
				}
			}

			addActive := a.page == pageAddPhone
			addRow := navButton(c, "nav-add-phone", addActive, func() {
				mg.Text(c, "+ Add phone").FontSize(fsSmall).FontWeight(fwMedium).TextColor(p.accent)
			})
			if addRow.Clicked() {
				a.page = pageAddPhone
			}
		})

		mg.Box(c).Height(1).Background(p.line).Margin(sp1, 0)

		actRow := navButton(c, "nav-activity", a.page == pageActivity, func() {
			mg.Text(c, "Activity").FontSize(fsSmall).FontWeight(fwMedium).TextColor(p.ink)
		})
		if actRow.Clicked() {
			a.page = pageActivity
			a.act.dirty = true
		}

		setRow := navButton(c, "nav-settings", a.page == pageSettings, func() {
			mg.Text(c, "Settings").FontSize(fsSmall).FontWeight(fwMedium).TextColor(p.ink)
		})
		if setRow.Clicked() {
			a.page = pageSettings
			a.set.agentsDirty = true
		}

		stopBtn := mg.ButtonBase(c.Key("nav-stop-all")).Padding(8, 10).Radius(rControl).
			Border(1, p.red.Alpha(0.35)).Background(p.redTint).AlignItems(mg.Center).Label("Stop all")
		if stopBtn.Clicked() {
			a.callAsync(a.api.StopAll, "Stop all")
		}
		stopBtn.Children(func() {
			mg.Text(c, "Stop all").FontSize(fsSmall).FontWeight(fwSemibold).TextColor(p.red)
			mg.Spacer(c)
			if a.shortcutText != "" {
				mg.Text(c, a.shortcutText).FontSize(fsCaption).TextColor(p.red.Alpha(0.8))
			}
		})
	})
}
