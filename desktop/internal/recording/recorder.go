package recording

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
)

// Options configure a task video Recorder.
type Options struct {
	Path         string
	Stream       driver.Stream
	PrivacyPause func() bool // Returns true while locked screen, blocked app, or human takeover is active.
}

// Summary describes a finished recording.
type Summary struct {
	Path          string
	Codec         string
	Width         int
	Height        int
	DurationMS    int64
	Size          int64
	FramesWritten int
	PausedFrames  int
}

// Recorder reads frames from a driver.Stream and writes a privacy-gated fMP4 file.
type Recorder struct {
	opts   Options
	file   *os.File
	writer *Writer
	cancel context.CancelFunc
	done   chan struct{}

	mu          sync.Mutex
	summary     Summary
	inited      bool
	pausedNeedK bool
	lastPTSUS   uint64
	hasLastPTS  bool
	cfg         *driver.StreamConfig
	err         error
	stopped     bool
}

// Start begins consuming Stream events and writing fragments to opts.Path.
func Start(ctx context.Context, opts Options) (*Recorder, error) {
	if opts.Path == "" {
		return nil, errors.New("recording path is required")
	}
	if opts.Stream == nil {
		return nil, errors.New("recording stream is required")
	}
	if err := os.MkdirAll(filepath.Dir(opts.Path), 0o700); err != nil {
		return nil, fmt.Errorf("create recording dir: %w", err)
	}
	f, err := os.OpenFile(opts.Path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return nil, fmt.Errorf("open recording file: %w", err)
	}

	rctx, cancel := context.WithCancel(ctx)
	r := &Recorder{
		opts:   opts,
		file:   f,
		writer: NewWriter(f),
		cancel: cancel,
		done:   make(chan struct{}),
		summary: Summary{
			Path: opts.Path,
		},
	}
	go r.run(rctx)
	return r, nil
}

func (r *Recorder) run(ctx context.Context) {
	defer close(r.done)

	events := r.opts.Stream.Events()
	for {
		select {
		case <-ctx.Done():
			return
		case ev, ok := <-events:
			if !ok {
				return
			}
			if ev.Err != nil {
				r.mu.Lock()
				r.err = ev.Err
				r.mu.Unlock()
				return
			}
			if ev.Config != nil {
				r.mu.Lock()
				r.cfg = ev.Config
				r.summary.Codec = ev.Config.Codec
				r.summary.Width = ev.Config.Width
				r.summary.Height = ev.Config.Height
				r.mu.Unlock()
			}
			if ev.Frame != nil {
				if err := r.handleFrame(ev.Frame); err != nil {
					r.mu.Lock()
					r.err = err
					r.mu.Unlock()
					return
				}
			}
		}
	}
}

func (r *Recorder) handleFrame(fr *driver.StreamFrame) error {
	r.mu.Lock()
	defer r.mu.Unlock()

	if r.opts.PrivacyPause != nil && r.opts.PrivacyPause() {
		r.summary.PausedFrames++
		r.pausedNeedK = true
		r.hasLastPTS = false
		return nil
	}
	if (r.pausedNeedK || !r.inited) && !fr.Keyframe {
		r.summary.PausedFrames++
		return nil
	}
	if r.cfg == nil || r.cfg.Width <= 0 || r.cfg.Height <= 0 || len(r.cfg.Description) == 0 {
		return nil
	}

	if !r.inited {
		if err := r.writer.WriteInit(r.cfg.Codec, r.cfg.Width, r.cfg.Height, r.cfg.Description); err != nil {
			return err
		}
		r.inited = true
	}

	r.pausedNeedK = false
	var durTicks uint32 = 3000 // ~33ms default for first frame / discontinuity
	var durMS int64 = 33
	if r.hasLastPTS && fr.TimestampUS > r.lastPTSUS {
		deltaUS := fr.TimestampUS - r.lastPTSUS
		if deltaUS > 0 && deltaUS < 2_000_000 {
			durTicks = uint32((deltaUS * videoTimescale) / 1_000_000)
			if durTicks == 0 {
				durTicks = 1
			}
			durMS = int64(deltaUS / 1000)
		}
	}
	r.lastPTSUS = fr.TimestampUS
	r.hasLastPTS = true

	if err := r.writer.WriteSample(fr.Data, durTicks, fr.Keyframe); err != nil {
		return err
	}
	r.summary.FramesWritten++
	r.summary.DurationMS += durMS
	return nil
}

// Stop terminates recording, closes the stream and file, removes empty files,
// and returns the final Summary.
func (r *Recorder) Stop() (Summary, error) {
	r.mu.Lock()
	if r.stopped {
		sum := r.summary
		err := r.err
		r.mu.Unlock()
		return sum, err
	}
	r.stopped = true
	r.mu.Unlock()

	r.cancel()
	_ = r.opts.Stream.Close()
	<-r.done

	r.mu.Lock()
	defer r.mu.Unlock()

	if r.file != nil {
		_ = r.file.Sync()
		if fi, err := r.file.Stat(); err == nil {
			r.summary.Size = fi.Size()
		}
		_ = r.file.Close()
		r.file = nil
	}
	if r.summary.FramesWritten == 0 {
		_ = os.Remove(r.summary.Path)
		r.summary.Size = 0
	}
	return r.summary, r.err
}
