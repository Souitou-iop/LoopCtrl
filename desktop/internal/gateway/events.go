package gateway

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"sync"
	"time"
)

// WebhookConfig forwards gateway events to an external HTTP sink such as
// CY-Horizon's cmh-bridge /events endpoint.
type WebhookConfig struct {
	URL   string
	Token string
}

type eventBus struct {
	webhook WebhookConfig
	http    *http.Client

	mu   sync.Mutex
	subs map[chan Event]struct{}

	queue chan Event
	stop  chan struct{}
	wg    sync.WaitGroup
}

func newEventBus(wh WebhookConfig) *eventBus {
	b := &eventBus{
		webhook: wh,
		http:    &http.Client{Timeout: 5 * time.Second},
		subs:    make(map[chan Event]struct{}),
		queue:   make(chan Event, 128),
		stop:    make(chan struct{}),
	}
	if wh.URL != "" {
		b.wg.Add(1)
		go b.webhookWorker()
	}
	return b
}

func (b *eventBus) Subscribe(ctx context.Context) <-chan Event {
	ch := make(chan Event, 32)
	b.mu.Lock()
	b.subs[ch] = struct{}{}
	b.mu.Unlock()

	go func() {
		<-ctx.Done()
		b.mu.Lock()
		delete(b.subs, ch)
		close(ch)
		b.mu.Unlock()
	}()
	return ch
}

func (b *eventBus) Emit(ev Event) {
	if ev.At.IsZero() {
		ev.At = time.Now()
	}
	b.mu.Lock()
	for ch := range b.subs {
		select {
		case ch <- ev:
		default:
		}
	}
	b.mu.Unlock()

	if b.webhook.URL != "" {
		select {
		case b.queue <- ev:
		default:
		}
	}
}

func (b *eventBus) webhookWorker() {
	defer b.wg.Done()
	for {
		select {
		case <-b.stop:
			return
		case ev := <-b.queue:
			b.postWebhook(ev)
		}
	}
}

func (b *eventBus) postWebhook(ev Event) {
	// Wrap in {kind, payload} so CY-Horizon's cmh-bridge POST /events accepts it directly.
	env := struct {
		Kind    string `json:"kind"`
		Payload Event  `json:"payload"`
	}{
		Kind:    ev.Type,
		Payload: ev,
	}
	body, err := json.Marshal(env)
	if err != nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, b.webhook.URL, bytes.NewReader(body))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	if b.webhook.Token != "" {
		req.Header.Set("Authorization", "Bearer "+b.webhook.Token)
	}
	resp, err := b.http.Do(req)
	if err == nil {
		resp.Body.Close()
	}
}

func (b *eventBus) Close() {
	close(b.stop)
	b.wg.Wait()
}
