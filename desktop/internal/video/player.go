package video

import (
	"bytes"
	"context"
	"image"
	"image/draw"
	_ "image/jpeg"
	_ "image/png"
	"sync"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
)

// PlayerOptions configure a live mirror Player.
type PlayerOptions struct {
	Stream           driver.Stream
	FallbackSnapshot func(ctx context.Context) ([]byte, error)
	FallbackPoll     time.Duration
	OnFrame          func()
}

// Frame holds the most recently decoded mirror image.
type Frame struct {
	Image  *image.RGBA
	Width  int
	Height int
	Seq    uint64
	Mode   string // "ffmpeg" | "snapshot"
}

// Player decodes stream frames via FFmpeg when available and seamlessly falls back
// to JPEG snapshots when FFmpeg is absent or a synthetic test stream runs.
type Player struct {
	opts   PlayerOptions
	cancel context.CancelFunc
	done   chan struct{}

	mu         sync.Mutex
	latest     Frame
	dec        *Decoder
	codec      Codec
	params     [][]byte
	nalLenSize int
	useSnap    bool
	lastSnapAt time.Time
	closed     bool
}

// Start creates and starts a Player consuming opts.Stream (or Snapshot fallback).
func Start(ctx context.Context, opts PlayerOptions) *Player {
	pctx, cancel := context.WithCancel(ctx)
	if opts.FallbackPoll <= 0 {
		opts.FallbackPoll = 600 * time.Millisecond
	}
	p := &Player{
		opts:   opts,
		cancel: cancel,
		done:   make(chan struct{}),
	}
	go p.run(pctx)
	return p
}

// Latest returns the most recently rendered RGBA image and sequence counter.
func (p *Player) Latest() Frame {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.latest
}

// Close shuts down the Player and closes any open stream or FFmpeg decoder.
func (p *Player) Close() {
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return
	}
	p.closed = true
	p.mu.Unlock()

	p.cancel()
	if p.opts.Stream != nil {
		_ = p.opts.Stream.Close()
	}
	<-p.done

	p.mu.Lock()
	if p.dec != nil {
		p.dec.Close()
		p.dec = nil
	}
	p.mu.Unlock()
}

func (p *Player) run(ctx context.Context) {
	defer close(p.done)

	var events <-chan driver.StreamEvent
	if p.opts.Stream != nil {
		events = p.opts.Stream.Events()
	}

	ticker := time.NewTicker(p.opts.FallbackPoll)
	defer ticker.Stop()

	// Grab one snapshot immediately if available so the mirror opens fast.
	p.trySnapshot(ctx, true)

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			p.mu.Lock()
			snapMode := p.useSnap || p.latest.Seq == 0 || p.dec == nil
			p.mu.Unlock()
			if snapMode {
				p.trySnapshot(ctx, false)
			}
		case ev, ok := <-events:
			if !ok {
				events = nil
				if p.opts.FallbackSnapshot == nil {
					return
				}
				continue
			}
			if ev.Err != nil {
				p.enableSnapshotFallback()
				p.trySnapshot(ctx, true)
				continue
			}
			if ev.Config != nil {
				p.handleConfig(ev.Config)
			}
			if ev.Frame != nil {
				p.handleFrame(ctx, ev.Frame)
			}
		}
	}
}

func (p *Player) handleConfig(cfg *driver.StreamConfig) {
	codec := NormalizeCodec(cfg.Codec)
	var params [][]byte
	nalLen := 4
	var err error
	if codec == CodecHEVC {
		params, nalLen, err = ParseHVCC(cfg.Description)
	} else {
		params, nalLen, err = ParseAVCC(cfg.Description)
	}
	if err != nil {
		p.enableSnapshotFallback()
		return
	}

	dec, err := NewDecoder(codec)
	p.mu.Lock()
	if p.dec != nil {
		p.dec.Close()
		p.dec = nil
	}
	p.codec = codec
	p.params = params
	p.nalLenSize = nalLen
	if err != nil {
		p.useSnap = true
	} else {
		p.dec = dec
		p.useSnap = false
	}
	p.mu.Unlock()
}

func (p *Player) handleFrame(ctx context.Context, fr *driver.StreamFrame) {
	p.mu.Lock()
	dec := p.dec
	useSnap := p.useSnap
	params := p.params
	nalLen := p.nalLenSize
	p.mu.Unlock()

	if dec == nil || useSnap {
		p.trySnapshot(ctx, false)
		return
	}

	annex, err := ToAnnexB(params, nalLen, fr.Data, fr.Keyframe)
	if err != nil {
		p.enableSnapshotFallback()
		p.trySnapshot(ctx, true)
		return
	}
	rgba, ok, err := dec.Decode(annex, fr.Keyframe)
	if err != nil {
		p.enableSnapshotFallback()
		p.trySnapshot(ctx, true)
		return
	}
	if ok && rgba != nil {
		p.publish(rgba, "ffmpeg")
	}
}

func (p *Player) enableSnapshotFallback() {
	p.mu.Lock()
	p.useSnap = true
	p.mu.Unlock()
}

func (p *Player) trySnapshot(ctx context.Context, force bool) {
	if p.opts.FallbackSnapshot == nil {
		return
	}
	p.mu.Lock()
	if !force && time.Since(p.lastSnapAt) < 120*time.Millisecond {
		p.mu.Unlock()
		return
	}
	p.lastSnapAt = time.Now()
	p.mu.Unlock()

	raw, err := p.opts.FallbackSnapshot(ctx)
	if err != nil || len(raw) == 0 {
		return
	}
	img, _, err := image.Decode(bytes.NewReader(raw))
	if err != nil {
		return
	}
	rgba, ok := img.(*image.RGBA)
	if !ok {
		b := img.Bounds()
		rgba = image.NewRGBA(image.Rect(0, 0, b.Dx(), b.Dy()))
		draw.Draw(rgba, rgba.Bounds(), img, b.Min, draw.Src)
	}
	p.publish(rgba, "snapshot")
}

func (p *Player) publish(img *image.RGBA, mode string) {
	b := img.Bounds()
	p.mu.Lock()
	p.latest = Frame{
		Image:  img,
		Width:  b.Dx(),
		Height: b.Dy(),
		Seq:    p.latest.Seq + 1,
		Mode:   mode,
	}
	cb := p.opts.OnFrame
	p.mu.Unlock()

	if cb != nil {
		cb()
	}
}
