package ui

import (
	"context"
	"image"
	"image/color"
	"strings"
	"time"

	mg "github.com/egoist/mygo/ui"
	"rsc.io/qr"
)

type addState struct {
	endpoint   string
	relayLabel string
	inviteURL  string
	qrBitmap   *mg.Bitmap
	statusMsg  string
	busy       bool
}

func (a *app) addPhonePage(c *mg.Context) {
	p := pal(c)
	s := &a.add

	mg.Scroll(c).Grow(1).MinWidth(0).Padding(sp6).Children(func() {
		mg.Column(c).MaxWidth(680).Gap(sp5).Children(func() {
			mg.Text(c, "Add Phone").FontSize(fsTitle2).FontWeight(fwSemibold).TextColor(p.ink)
			mg.Text(c, "Connect iOS devices over USB, LAN, Tailnet, or self-hosted LoopCtrl Relay.").FontSize(fsBody).TextColor(p.ink2)

			if s.statusMsg != "" {
				mg.Box(c).Padding(sp3).Radius(rControl).Background(p.accentTint).Border(1, p.accent.Alpha(0.35)).Children(func() {
					mg.Text(c, s.statusMsg).FontSize(fsSmall).TextColor(p.ink)
				})
			}

			// 1. Direct Endpoint (USB / LAN / Tailnet)
			mg.Column(c).Padding(sp4).Radius(rCard).Background(p.card).Border(1, p.line).Gap(sp3).Children(func() {
				mg.Text(c, "1. Direct Endpoint (USB / LAN / Tailnet)").FontSize(fsHeadline).FontWeight(fwSemibold).TextColor(p.ink)
				mg.Text(c, "Enter host:port or https://... URL served by LoopCtrl on your iPhone.").FontSize(fsSmall).TextColor(p.ink2)
				mg.Row(c).Gap(sp2).AlignItems(mg.Center).Children(func() {
					mg.TextInput(c.Key("ep-field"), &s.endpoint).Grow(1).Placeholder("e.g. 127.0.0.1:8080 or 192.168.1.42:8080")
					if primaryActionButton(c, "Connect").Clicked() && strings.TrimSpace(s.endpoint) != "" {
						ep := strings.TrimSpace(s.endpoint)
						s.busy = true
						s.statusMsg = "Connecting to " + ep + "..."
						go func() {
							err := a.api.AddEndpoint(ep)
							a.post(func() {
								s.busy = false
								if err != nil {
									s.statusMsg = "Connection failed: " + err.Error()
								} else {
									s.statusMsg = "Added endpoint: " + ep
									s.endpoint = ""
									a.refreshData()
								}
							})
						}()
					}
				})
			})

			// 2. USB Pairing (loopctrl-pair)
			mg.Column(c).Padding(sp4).Radius(rCard).Background(p.card).Border(1, p.line).Gap(sp3).Children(func() {
				mg.Text(c, "2. iOS USB Pairing (iOS 16–26+)").FontSize(fsHeadline).FontWeight(fwSemibold).TextColor(p.ink)
				mg.Text(c, "Invokes loopctrl-pair --json to pair USB devices and unlock DDI.").FontSize(fsSmall).TextColor(p.ink2)
				if softButton(c, "Pair via USB").Clicked() {
					if a.opt.RunPairUSB == nil {
						s.statusMsg = "USB pairing helper unavailable in current mode (use loopctrl-pair CLI)."
					} else {
						s.busy = true
						s.statusMsg = "Scanning USB devices..."
						go func() {
							ctx, cancel := context.WithTimeout(a.ctx, 30*time.Second)
							out, err := a.opt.RunPairUSB(ctx)
							cancel()
							a.post(func() {
								s.busy = false
								if err != nil {
									s.statusMsg = "USB pair failed: " + err.Error()
								} else {
									s.statusMsg = "USB paired: " + out
									a.refreshData()
								}
							})
						}()
					}
				}
			})

			// 3. Relay Enrollment QR
			mg.Column(c).Padding(sp4).Radius(rCard).Background(p.card).Border(1, p.line).Gap(sp3).Children(func() {
				mg.Text(c, "3. Self-Hosted Relay Enrollment QR").FontSize(fsHeadline).FontWeight(fwSemibold).TextColor(p.ink)
				mg.Text(c, "Generate a signed LoopCtrl Relay invite link + scannable QR code.").FontSize(fsSmall).TextColor(p.ink2)
				mg.Row(c).Gap(sp2).AlignItems(mg.Center).Children(func() {
					mg.TextInput(c.Key("relay-org"), &s.relayLabel).Grow(1).Placeholder("Organization / Fleet label")
					if softButton(c, "Generate QR").Clicked() {
						if a.opt.CreateRelayEnroll == nil {
							s.statusMsg = "Configure --relay-url to mint Relay enrollment QR codes."
						} else {
							lbl := strings.TrimSpace(s.relayLabel)
							s.busy = true
							s.statusMsg = "Minting Relay enrollment invite..."
							go func() {
								ctx, cancel := context.WithTimeout(a.ctx, 15*time.Second)
								url, err := a.opt.CreateRelayEnroll(ctx, lbl)
								cancel()
								a.post(func() {
									s.busy = false
									if err != nil {
										s.statusMsg = "Relay enroll failed: " + err.Error()
										return
									}
									s.setInviteQR(url)
									s.statusMsg = "Enrollment QR ready"
								})
							}()
						}
					}
				})
				if s.qrBitmap != nil {
					mg.Row(c).Gap(sp4).AlignItems(mg.Center).Children(func() {
						mg.Box(c).Padding(sp2).Radius(rSmall).Background(p.white).Border(1, p.line).Children(func() {
							mg.Image(c, s.qrBitmap).Size(156, 156)
						})
						mg.Column(c).Grow(1).MinWidth(0).Gap(sp1).Children(func() {
							mg.Text(c, "Invite URL").FontSize(fsCaption).FontWeight(fwSemibold).TextColor(p.ink2)
							mg.Text(c, s.inviteURL).FontSize(fsSmall).TextColor(p.ink)
						})
					})
				}
			})

			// Explicit Android Future Support Plan notice.
			mg.Column(c).Padding(sp3).Radius(rControl).Background(p.bg2).Border(1, p.line).Gap(sp1).Children(func() {
				mg.Text(c, "Android Support (Future Plan / 未来支持计划)").FontSize(fsSmall).FontWeight(fwSemibold).TextColor(p.ink2)
				mg.Text(c, "Main focus is Desktop + iOS. Cross-platform driver interfaces are reserved for future Android (adb + scrcpy) integration.").FontSize(fsCaption).TextColor(p.ink3)
			})
		})
	})
}

func (s *addState) setInviteQR(inviteURL string) {
	s.inviteURL = inviteURL
	code, err := qr.Encode(inviteURL, qr.M)
	if err != nil {
		return
	}
	scale := 6
	margin := 2
	dim := (code.Size + 2*margin) * scale
	img := image.NewRGBA(image.Rect(0, 0, dim, dim))
	white := color.RGBA{R: 255, G: 255, B: 255, A: 255}
	black := color.RGBA{R: 18, G: 18, B: 24, A: 255}
	for y := 0; y < dim; y++ {
		for x := 0; x < dim; x++ {
			mx := x/scale - margin
			my := y/scale - margin
			c := white
			if mx >= 0 && mx < code.Size && my >= 0 && my < code.Size && code.Black(mx, my) {
				c = black
			}
			img.SetRGBA(x, y, c)
		}
	}
	s.qrBitmap = mg.NewBitmap(img)
}
