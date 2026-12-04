package ui

import (
	"context"
	"fmt"
	"image"
	"image/color"

	mg "github.com/egoist/mygo/ui"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/video"
)

type mirror struct {
	a      *app
	id     string
	player *video.Player
	bitmap *mg.Bitmap
	seq    uint64
	picW   int
	picH   int
	boxW   float32
	boxH   float32
	down   bool
	active bool
}

func (a *app) phonesPage(c *mg.Context) {
	p := pal(c)
	if len(a.devices) == 0 {
		mg.Column(c).Grow(1).Center().Gap(sp3).Padding(sp6).Children(func() {
			mg.Text(c, "No phones connected").FontSize(fsTitle2).FontWeight(fwSemibold).TextColor(p.ink)
			mg.Text(c, "Connect an iPhone via USB/LAN/Tailnet/Relay or run with --fake to simulate.").FontSize(fsBody).TextColor(p.ink2)
			if primaryActionButton(c, "+ Add phone").Clicked() {
				a.page = pageAddPhone
			}
		})
		return
	}

	mg.Row(c).Grow(1).MinHeight(0).AlignItems(mg.Stretch).Children(func() {
		mg.Column(c).Grow(1).MinWidth(0).Background(p.bg2).Padding(sp4).Gap(sp3).Children(func() {
			if a.sel == allPhones && len(a.devices) >= 2 {
				a.allPhonesGrid(c)
			} else if dev, ok := a.selectedDevice(); ok {
				a.singlePhoneStage(c, dev)
			}
		})
		a.rightPanel(c)
	})
}

func (a *app) allPhonesGrid(c *mg.Context) {
	p := pal(c)
	mg.Row(c).AlignItems(mg.Center).Children(func() {
		mg.Text(c, fmt.Sprintf("All Phones (%d)", len(a.devices))).FontSize(fsTitle3).FontWeight(fwSemibold).TextColor(p.ink)
	})
	mg.Scroll(c).Grow(1).MinHeight(0).Children(func() {
		mg.Row(c).Gap(sp4).Children(func() {
			for _, d := range a.devices {
				dev := d
				m := a.mirrorFor(dev.Info.ID)
				m.active = true
				card := mg.Column(c.Key("tile-"+dev.Info.ID)).Width(220).Padding(sp3).Radius(rCard).
					Background(p.card).Border(1, p.line).Gap(sp2)
				card.Children(func() {
					mg.Row(c).Gap(sp2).AlignItems(mg.Center).Children(func() {
						statusDot(c, statusColor(p, dev.Status))
						mg.Text(c, dev.Info.Name).FontSize(fsSmall).FontWeight(fwSemibold).TextColor(p.ink).NoWrap()
					})
					mg.Text(c, dev.StatusLine).FontSize(fsCaption).TextColor(p.ink2).NoWrap()
					bm := m.ensureBitmap()
					mg.Box(c).Width(196).Height(340).Radius(rSmall).Background(p.phone).Center().Children(func() {
						if bm != nil {
							mg.Image(c, bm).Fill()
						}
					})
					if softButton(c, "Open").Clicked() {
						a.sel = dev.Info.ID
					}
				})
			}
		})
	})
}

func (a *app) singlePhoneStage(c *mg.Context, dev gateway.DeviceView) {
	p := pal(c)
	m := a.mirrorFor(dev.Info.ID)
	m.active = true

	// Top header + optional takeover banner.
	mg.Row(c).AlignItems(mg.Center).Gap(sp2).Children(func() {
		statusDot(c, statusColor(p, dev.Status))
		mg.Text(c, dev.Info.Name).FontSize(fsTitle3).FontWeight(fwSemibold).TextColor(p.ink)
		badgeChip(c, transportBadge(dev.Info.Transport), p.ink2, p.bg3)
		badgeChip(c, dev.StatusLine, statusColor(p, dev.Status), p.bg)
		mg.Spacer(c)
	})

	if dev.Status == gateway.DeviceInControl {
		mg.Row(c).Padding(sp2, sp3).Radius(rControl).Background(p.accentTint).Border(1, p.accent.Alpha(0.35)).
			AlignItems(mg.Center).Gap(sp3).Children(func() {
			mg.Text(c, "You're in control — agent actions on this phone are paused.").FontSize(fsSmall).FontWeight(fwMedium).TextColor(p.accent)
			mg.Spacer(c)
			if primaryActionButton(c, "Hand back").Clicked() {
				id := dev.Info.ID
				a.callAsync(func() error { return a.api.HandBack(id, "handed back from desktop") }, "Hand back")
			}
		})
	}

	// Interactive bezel mirror area.
	mg.Column(c).Grow(1).MinHeight(0).Center().Children(func() {
		bezelW, bezelH := float32(310), float32(600)
		if _, winH := c.Size(); winH > 0 && winH < 780 {
			bezelH = max(360, winH-220)
			bezelW = bezelH * 0.50
		}
		m.boxW, m.boxH = bezelW, bezelH

		scr := mg.Box(c.Key("mirror-"+dev.Info.ID)).Width(bezelW).Height(bezelH).Radius(24).
			Border(3, p.line2).Background(p.phone).Center().
			Label("Phone screen " + dev.Info.Name)
		scr.HandleInput(func(ev mg.InputEvent) bool {
			return a.handleMirrorInput(m, dev.Info.ID, ev)
		})
		scr.Children(func() {
			if bm := m.ensureBitmap(); bm != nil {
				mg.Image(c, bm).Fill()
			} else {
				mg.Column(c).Center().Gap(sp2).Children(func() {
					mg.Text(c, dev.Info.Name).FontSize(fsBody).FontWeight(fwSemibold).TextColor(p.white)
					mg.Text(c, "Click mirror to take control").FontSize(fsCaption).TextColor(p.ink3)
				})
			}
		})
	})

	// Hardware / manual control strip.
	mg.Row(c).Padding(sp2, sp3).Radius(rCard).Background(p.card).Border(1, p.line).Gap(sp2).AlignItems(mg.Center).Children(func() {
		if softButton(c, "Home").Clicked() {
			id := dev.Info.ID
			a.callAsync(func() error { return a.api.Key(id, driver.KeyHome) }, "Home key")
		}
		if softButton(c, "Back").Clicked() {
			id := dev.Info.ID
			a.callAsync(func() error { return a.api.Key(id, driver.KeyBack) }, "Back key")
		}
		if dev.Status == gateway.DeviceInControl {
			if primaryActionButton(c, "Hand back").Clicked() {
				id := dev.Info.ID
				a.callAsync(func() error { return a.api.HandBack(id, "") }, "Hand back")
			}
		} else {
			if softButton(c, "Take over").Clicked() {
				id := dev.Info.ID
				a.callAsync(func() error { return a.api.TakeOver(id) }, "Take over")
			}
		}
		if dev.TaskID != "" {
			if dangerActionButton(c, "Stop").Clicked() {
				id := dev.Info.ID
				a.callAsync(func() error { return a.api.Stop(id) }, "Stop task")
			}
		}
		mg.Spacer(c)
		mg.TextInput(c.Key("quick-text"), &a.quickInput).Width(180).Placeholder("Send text to phone...")
		if softButton(c, "Send").Clicked() && a.quickInput != "" {
			id := dev.Info.ID
			txt := a.quickInput
			a.quickInput = ""
			a.callAsync(func() error { return a.api.Text(id, txt) }, "Send text")
		}
	})
}

func (a *app) handleMirrorInput(m *mirror, deviceID string, ev mg.InputEvent) bool {
	if m.boxW <= 0 || m.boxH <= 0 {
		return false
	}
	pw, ph := float64(m.picW), float64(m.picH)
	if pw <= 1 || ph <= 1 {
		pw, ph = 402, 874
	}
	pt := screen.Point{
		X: (float64(ev.X) / float64(m.boxW)) * pw,
		Y: (float64(ev.Y) / float64(m.boxH)) * ph,
	}
	switch ev.Kind {
	case mg.InputPointerDown:
		if ev.Button == 1 {
			a.callAsync(func() error { return a.api.Key(deviceID, driver.KeyBack) }, "Back key")
			return true
		}
		m.down = true
		a.callAsync(func() error { return a.api.Touch(deviceID, driver.TouchDown, pt) }, "Touch down")
		return true
	case mg.InputPointerMove:
		if m.down {
			a.callAsync(func() error { return a.api.Touch(deviceID, driver.TouchMove, pt) }, "Touch move")
			return true
		}
	case mg.InputPointerUp:
		if m.down {
			m.down = false
			act := driver.TouchUp
			if ev.Canceled {
				act = driver.TouchCancel
			}
			a.callAsync(func() error { return a.api.Touch(deviceID, act, pt) }, "Touch up")
			return true
		}
	}
	return false
}

func (a *app) mirrorFor(id string) *mirror {
	m := a.mirrors[id]
	if m != nil {
		return m
	}
	m = &mirror{a: a, id: id}
	a.mirrors[id] = m
	if !a.noVideo && !a.unseen {
		m.start()
	}
	return m
}

func (m *mirror) start() {
	if m.player != nil {
		return
	}
	go func() {
		st, _ := m.a.api.Stream(m.a.ctx, m.id, driver.StreamOptions{Quality: "medium", Codec: "h264"})

		pl := video.Start(m.a.ctx, video.PlayerOptions{
			Stream: st,
			FallbackSnapshot: func(ctx context.Context) ([]byte, error) {
				b, _, err := m.a.api.Screenshot(ctx, m.id)
				return b, err
			},
			OnFrame: func() {
				m.a.post(func() {
					if m.a.main != nil {
						m.a.main.Invalidate()
					}
				})
			},
		})
		m.a.post(func() {
			if m.a.mirrors[m.id] != m {
				pl.Close()
				return
			}
			m.player = pl
		})
	}()
}

func (m *mirror) ensureBitmap() *mg.Bitmap {
	if m.player != nil {
		fr := m.player.Latest()
		if fr.Image != nil && fr.Seq != m.seq {
			m.seq = fr.Seq
			m.picW, m.picH = fr.Width, fr.Height
			if m.bitmap == nil {
				m.bitmap = mg.NewBitmap(fr.Image)
			} else {
				m.bitmap.Update(fr.Image)
			}
		}
	}
	if m.bitmap == nil {
		// Provide crisp dark surface bitmap until first decoded frame arrives.
		img := image.NewRGBA(image.Rect(0, 0, 16, 32))
		for y := 0; y < 32; y++ {
			for x := 0; x < 16; x++ {
				img.SetRGBA(x, y, color.RGBA{R: 18, G: 19, B: 24, A: 255})
			}
		}
		m.bitmap = mg.NewBitmap(img)
	}
	return m.bitmap
}

func (a *app) sweepMirrors() {
	for id, m := range a.mirrors {
		if !m.active {
			if m.player != nil {
				m.player.Close()
				m.player = nil
			}
			delete(a.mirrors, id)
			continue
		}
		m.active = false
	}
}

func (a *app) closeMirrors() {
	for id, m := range a.mirrors {
		if m.player != nil {
			m.player.Close()
			m.player = nil
		}
		delete(a.mirrors, id)
	}
}
