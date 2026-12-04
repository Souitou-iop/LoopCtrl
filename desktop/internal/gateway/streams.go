package gateway

import (
	"context"
	"sync"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
)

// streamHub multiplexes a single upstream driver.Stream across all viewers
// (WebMirror, desktop UI, future recorder) so the phone only runs one encoder.
type streamHub struct {
	deviceID   string
	open       func(context.Context, driver.StreamOptions) (driver.Stream, error)
	onHuman    func(deviceID string)
	onLANHints func(deviceID string, addrs []string)

	mu       sync.Mutex
	upstream driver.Stream
	cancel   context.CancelFunc
	lastCfg  *driver.StreamConfig
	lastSt   *driver.StreamState
	sinceKF  []driver.StreamFrame
	subs     map[*hubSub]struct{}
	running  bool
}

type hubSub struct {
	hub       *streamHub
	ch        chan driver.StreamEvent
	done      chan struct{}
	closeOnce sync.Once
	closed    bool
	mu        sync.Mutex
}

func newStreamHub(
	deviceID string,
	openFn func(context.Context, driver.StreamOptions) (driver.Stream, error),
	onHuman func(string),
	onLANHints func(string, []string),
) *streamHub {
	return &streamHub{
		deviceID:   deviceID,
		open:       openFn,
		onHuman:    onHuman,
		onLANHints: onLANHints,
		subs:       make(map[*hubSub]struct{}),
	}
}

func (h *streamHub) Subscribe(ctx context.Context, opt driver.StreamOptions) (driver.Stream, error) {
	sub := &hubSub{
		hub:  h,
		ch:   make(chan driver.StreamEvent, 48),
		done: make(chan struct{}),
	}

	h.mu.Lock()
	h.subs[sub] = struct{}{}
	cfg := h.lastCfg
	st := h.lastSt
	frames := make([]driver.StreamFrame, len(h.sinceKF))
	copy(frames, h.sinceKF)
	needStart := !h.running
	h.mu.Unlock()

	if needStart {
		if err := h.start(opt); err != nil {
			h.removeSub(sub)
			return nil, err
		}
	}

	// Immediately replay latest config + state + GOP since last keyframe to late joiners.
	if cfg != nil {
		sub.trySend(driver.StreamEvent{Config: cfg})
	}
	if st != nil {
		sub.trySend(driver.StreamEvent{State: st})
	}
	for i := range frames {
		f := frames[i]
		sub.trySend(driver.StreamEvent{Frame: &f})
	}

	if ctx.Done() != nil {
		go func() {
			select {
			case <-ctx.Done():
				_ = sub.Close()
			case <-sub.done:
			}
		}()
	}
	return sub, nil
}

func (h *streamHub) start(opt driver.StreamOptions) error {
	h.mu.Lock()
	if h.running {
		h.mu.Unlock()
		return nil
	}
	ctx, cancel := context.WithCancel(context.Background())
	h.cancel = cancel
	h.running = true
	h.mu.Unlock()

	st, err := h.open(ctx, opt)
	if err != nil {
		cancel()
		h.mu.Lock()
		h.running = false
		h.cancel = nil
		h.mu.Unlock()
		return err
	}

	h.mu.Lock()
	h.upstream = st
	h.mu.Unlock()

	go h.pump(st)
	return nil
}

func (h *streamHub) pump(st driver.Stream) {
	defer func() {
		h.mu.Lock()
		if h.upstream == st {
			h.upstream = nil
		}
		h.running = false
		if h.cancel != nil {
			h.cancel()
			h.cancel = nil
		}
		subs := make([]*hubSub, 0, len(h.subs))
		for s := range h.subs {
			subs = append(subs, s)
		}
		h.mu.Unlock()
		for _, s := range subs {
			s.closeChan()
		}
	}()

	for ev := range st.Events() {
		if ev.Err != nil {
			h.broadcast(ev)
			return
		}
		if ev.State != nil {
			if ev.State.HumanOperating && h.onHuman != nil {
				h.onHuman(h.deviceID)
			}
			if len(ev.State.LAN) > 0 && h.onLANHints != nil {
				h.onLANHints(h.deviceID, ev.State.LAN)
			}
		}

		h.mu.Lock()
		if ev.Config != nil {
			cp := *ev.Config
			h.lastCfg = &cp
			h.sinceKF = nil
		}
		if ev.State != nil {
			cp := *ev.State
			h.lastSt = &cp
		}
		if ev.Frame != nil {
			if ev.Frame.Keyframe {
				h.sinceKF = []driver.StreamFrame{*ev.Frame}
			} else if len(h.sinceKF) < 120 {
				h.sinceKF = append(h.sinceKF, *ev.Frame)
			}
		}
		h.mu.Unlock()

		h.broadcast(ev)
	}
}

func (h *streamHub) broadcast(ev driver.StreamEvent) {
	h.mu.Lock()
	subs := make([]*hubSub, 0, len(h.subs))
	for s := range h.subs {
		subs = append(subs, s)
	}
	h.mu.Unlock()
	for _, s := range subs {
		s.trySend(ev)
	}
}

func (h *streamHub) removeSub(sub *hubSub) {
	h.mu.Lock()
	delete(h.subs, sub)
	empty := len(h.subs) == 0
	up := h.upstream
	cancel := h.cancel
	if empty {
		h.upstream = nil
		h.cancel = nil
		h.running = false
	}
	h.mu.Unlock()

	if empty {
		if cancel != nil {
			cancel()
		}
		if up != nil {
			_ = up.Close()
		}
	}
}

func (h *streamHub) RequestKeyFrame(ctx context.Context) error {
	h.mu.Lock()
	up := h.upstream
	h.mu.Unlock()
	if up == nil {
		return nil
	}
	return up.RequestKeyFrame(ctx)
}

func (h *streamHub) Streaming() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.running && len(h.subs) > 0
}

func (h *streamHub) Close() {
	h.mu.Lock()
	up := h.upstream
	cancel := h.cancel
	subs := make([]*hubSub, 0, len(h.subs))
	for s := range h.subs {
		subs = append(subs, s)
	}
	h.subs = map[*hubSub]struct{}{}
	h.upstream = nil
	h.cancel = nil
	h.running = false
	h.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if up != nil {
		_ = up.Close()
	}
	for _, s := range subs {
		s.closeChan()
	}
}

func (s *hubSub) Events() <-chan driver.StreamEvent { return s.ch }

func (s *hubSub) RequestKeyFrame(ctx context.Context) error {
	return s.hub.RequestKeyFrame(ctx)
}

func (s *hubSub) Close() error {
	s.hub.removeSub(s)
	s.closeChan()
	return nil
}

func (s *hubSub) trySend(ev driver.StreamEvent) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return
	}
	select {
	case s.ch <- ev:
	default:
		// Slow subscriber: drop queued non-keyframe messages rather than blocking upstream.
		if ev.Config != nil || (ev.Frame != nil && ev.Frame.Keyframe) || ev.State != nil {
			for len(s.ch) > 0 {
				<-s.ch
			}
			select {
			case s.ch <- ev:
			default:
			}
		}
	}
}

func (s *hubSub) closeChan() {
	s.closeOnce.Do(func() {
		s.mu.Lock()
		s.closed = true
		close(s.done)
		close(s.ch)
		s.mu.Unlock()
	})
}
