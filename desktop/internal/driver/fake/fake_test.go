package fake

import (
	"context"
	"testing"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

func TestFakeProviderAndScenes(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	p := NewProvider()
	infos, err := p.Discover(ctx)
	if err != nil || len(infos) != 1 {
		t.Fatalf("Discover failed: infos=%+v err=%v", infos, err)
	}
	dev, err := p.Open(ctx, infos[0].ID)
	if err != nil {
		t.Fatalf("Open failed: %v", err)
	}

	if err := dev.LaunchApp(ctx, "WhatsApp"); err != nil {
		t.Fatal(err)
	}
	scr, err := dev.Observe(ctx, driver.ObserveOptions{VisibleOnly: true})
	if err != nil || scr.BundleID != "net.whatsapp.WhatsApp" {
		t.Fatalf("Observe WhatsApp failed: scr=%+v err=%v", scr, err)
	}
	if err := dev.Type(ctx, "Quote attached", driver.TypeOptions{}); err != nil {
		t.Fatal(err)
	}
	if err := dev.Tap(ctx, screen.Point{X: 350, Y: 790}, driver.TapOptions{}); err != nil {
		t.Fatal(err)
	}

	st, err := dev.OpenStream(ctx, driver.StreamOptions{})
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	var sawCfg, sawFrame bool
	for range 4 {
		ev := <-st.Events()
		if ev.Config != nil {
			sawCfg = true
		}
		if ev.Frame != nil {
			sawFrame = true
		}
	}
	if !sawCfg || !sawFrame {
		t.Fatalf("expected config and frame from fake stream: cfg=%v frame=%v", sawCfg, sawFrame)
	}
}
