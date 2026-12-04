package ui

import (
	"bytes"
	"image"
	"image/color"
	"image/png"

	mg "github.com/egoist/mygo/ui"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
)

type palette struct {
	dark bool

	bg, bg2, bg3, sel, panel mg.Color
	line, line2              mg.Color
	ink, ink2, ink3          mg.Color

	accent, accentBtn, accentTint mg.Color
	amber, amberDot, amberTint    mg.Color
	red, redTint                  mg.Color
	green, white                  mg.Color
	wing, card, phone             mg.Color
}

var lightPalette = palette{
	bg: mg.Hex("#ffffff"), bg2: mg.Hex("#f7f7f8"), bg3: mg.Hex("#efeff2"),
	sel: mg.Hex("#e7e7ed"), panel: mg.Hex("#ffffff"),
	line: mg.Hex("#ebebef"), line2: mg.Hex("#d4d4dc"),
	ink: mg.Hex("#1d1d22"), ink2: mg.Hex("#5b5b64"), ink3: mg.Hex("#6c6c75"),
	accent: mg.Hex("#5450d6"), accentBtn: mg.Hex("#5450d6"), accentTint: mg.Hex("#f1f0fd"),
	amber: mg.Hex("#975800"), amberDot: mg.Hex("#df8601"), amberTint: mg.Hex("#fff7ed"),
	red: mg.Hex("#c32c18"), redTint: mg.Hex("#fef0ed"),
	green: mg.Hex("#2f9e5a"), white: mg.Hex("#ffffff"),
	wing: mg.Hex("#f5f5f7"), card: mg.Hex("#ffffff"), phone: mg.Hex("#131317"),
}

var darkPalette = palette{
	dark: true,
	bg:   mg.Hex("#1c1c1f"), bg2: mg.Hex("#212125"), bg3: mg.Hex("#2b2b30"),
	sel: mg.Hex("#323238"), panel: mg.Hex("#202024"),
	line: mg.Hex("#2e2e34"), line2: mg.Hex("#404047"),
	ink: mg.Hex("#ededf2"), ink2: mg.Hex("#b3b3bc"), ink3: mg.Hex("#8e8e98"),
	accent: mg.Hex("#9895ff"), accentBtn: mg.Hex("#5b57e0"), accentTint: mg.Hex("#262549"),
	amber: mg.Hex("#f7a74e"), amberDot: mg.Hex("#f7a74e"), amberTint: mg.Hex("#322a23"),
	red: mg.Hex("#f87a60"), redTint: mg.Hex("#3a1e19"),
	green: mg.Hex("#4cc38a"), white: mg.Hex("#ffffff"),
	wing: mg.Hex("#212125"), card: mg.Hex("#29292e"), phone: mg.Hex("#08080a"),
}

const (
	fsCaption  = 12
	fsSmall    = 13
	fsBody     = 14
	fsHeadline = 15
	fsTitle3   = 17
	fsTitle2   = 20

	fwRegular  = 400
	fwMedium   = 500
	fwSemibold = 600
	fwBold     = 700

	sp1 = 4
	sp2 = 8
	sp3 = 12
	sp4 = 16
	sp5 = 20
	sp6 = 24
	sp8 = 32

	rSmall   = 6
	rControl = 8
	rCard    = 12
	rSheet   = 16

	sidebarWidth    = 228
	rightPanelWidth = 330
	headerHeight    = 52
)

func pal(c *mg.Context) *palette {
	if c.Theme().Dark {
		return &darkPalette
	}
	return &lightPalette
}

func applyTheme(c *mg.Context) *palette {
	p := pal(c)
	t := *c.Theme()
	t.Background, t.Surface = p.bg, p.panel
	t.SurfaceHover, t.SurfacePressed = p.bg3, p.sel
	t.Border, t.Text, t.TextMuted = p.line2, p.ink, p.ink2
	t.Accent, t.AccentHover, t.AccentPressed, t.AccentText = p.accentBtn, p.accentBtn, p.accentBtn, p.white
	t.InactiveAccent = t.Accent
	t.Danger, t.Warning, t.Success = p.red, p.amberDot, p.green
	t.Focus = p.accent
	t.Selection = p.accent.Alpha(0.28)
	t.FontSize = fsBody
	t.Radius = rControl
	c.SetTheme(&t)
	return p
}

func statusDot(c *mg.Context, col mg.Color) mg.Element {
	return mg.Box(c).Size(8, 8).Radius(999).Background(col).Shrink(0)
}

func badgeChip(c *mg.Context, text string, fg, bg mg.Color) mg.Element {
	return mg.Box(c).Padding(2, 7).Radius(999).Background(bg).Children(func() {
		mg.Text(c, text).FontSize(fsCaption).FontWeight(fwMedium).TextColor(fg).NoWrap()
	})
}

func navButton(c *mg.Context, key any, active bool, fn func()) mg.Element {
	p := pal(c)
	b := mg.ButtonBase(c.Key(key)).Padding(7, 10).Radius(rControl).Gap(sp2).AlignItems(mg.Center).Justify(mg.Start)
	switch {
	case active:
		b.Background(p.sel)
	case b.Pressed():
		b.Background(p.sel)
	case b.Hovered():
		b.Background(p.bg3)
	}
	b.Children(fn)
	return b
}

func softButton(c *mg.Context, label string) mg.Element {
	p := pal(c)
	b := mg.ButtonBase(c).Padding(6, 12).Radius(rControl).Border(1, p.line2).Background(p.bg2).AlignItems(mg.Center).Justify(mg.Center).Label(label)
	if b.Pressed() {
		b.Background(p.sel)
	} else if b.Hovered() {
		b.Background(p.bg3)
	}
	b.Children(func() {
		mg.Text(c, label).FontSize(fsSmall).FontWeight(fwMedium).TextColor(p.ink).NoWrap()
	})
	return b
}

func primaryActionButton(c *mg.Context, label string) mg.Element {
	p := pal(c)
	b := mg.ButtonBase(c).Padding(6, 14).Radius(rControl).Background(p.accentBtn).AlignItems(mg.Center).Justify(mg.Center).Label(label)
	b.Children(func() {
		mg.Text(c, label).FontSize(fsSmall).FontWeight(fwSemibold).TextColor(p.white).NoWrap()
	})
	return b
}

func dangerActionButton(c *mg.Context, label string) mg.Element {
	p := pal(c)
	b := mg.ButtonBase(c).Padding(6, 12).Radius(rControl).Border(1, p.red.Alpha(0.45)).Background(p.redTint).AlignItems(mg.Center).Justify(mg.Center).Label(label)
	b.Children(func() {
		mg.Text(c, label).FontSize(fsSmall).FontWeight(fwSemibold).TextColor(p.red).NoWrap()
	})
	return b
}

func statusColor(p *palette, st gateway.DeviceStatus) mg.Color {
	switch st {
	case gateway.DeviceNeedsYou:
		return p.amberDot
	case gateway.DeviceInControl:
		return p.accent
	case gateway.DeviceWorking:
		return p.green
	case gateway.DeviceIdle:
		return p.green.Alpha(0.75)
	case gateway.DeviceNeedsSetup, gateway.DeviceLocked:
		return p.amber
	default:
		return p.ink3
	}
}

func transportBadge(t driver.TransportKind) string {
	switch t {
	case driver.TransportUSB:
		return "USB"
	case driver.TransportLAN:
		return "LAN"
	case driver.TransportTailnet:
		return "Tailnet"
	case driver.TransportRelay:
		return "Relay"
	case driver.TransportFake:
		return "Fake"
	default:
		return string(t)
	}
}

func makeAppIconPNG() []byte {
	img := image.NewNRGBA(image.Rect(0, 0, 32, 32))
	// Clean rounded phone silhouette with inner dot for tray/window icon.
	ink := color.NRGBA{R: 32, G: 32, B: 38, A: 255}
	accent := color.NRGBA{R: 84, G: 80, B: 214, A: 255}
	for y := 4; y < 28; y++ {
		for x := 9; x < 23; x++ {
			border := x == 9 || x == 22 || y == 4 || y == 27
			if border {
				img.SetNRGBA(x, y, ink)
			} else if y >= 13 && y <= 18 && x >= 13 && x <= 18 {
				img.SetNRGBA(x, y, accent)
			}
		}
	}
	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	return buf.Bytes()
}
