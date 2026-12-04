package loopctrl

import (
	"context"
	"crypto/ecdh"
	"encoding/binary"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver"
)

// ProviderOptions configures LoopCtrl multi-transport discovery.
type ProviderOptions struct {
	Endpoints            []string
	EnableMDNS           bool
	MDNSWait             time.Duration
	Relay                *RelayClient
	Store                *TokenStore
	ClientName           string
	CFAccessClientID     string
	CFAccessClientSecret string
	HTTPClient           *http.Client
	AutoPairLoopback     bool
	PairPrivKey          *ecdh.PrivateKey
}

type routeCandidate struct {
	transport driver.TransportKind
	endpoint  string
	name      string
	online    bool
	state     driver.State
	detail    string
}

// Provider discovers and opens LoopCtrl iOS devices across USB, LAN/mDNS,
// Tailnet, and self-hosted Relay, selecting the fastest available route per device_id.
type Provider struct {
	opts  ProviderOptions
	store *TokenStore

	mu        sync.Mutex
	endpoints []string
	lanHints  map[string][]string
	bestRoute map[string]routeCandidate
	devices   map[string]*Device
}

// NewProvider initializes a multi-transport LoopCtrl Provider.
func NewProvider(opts ProviderOptions) *Provider {
	store := opts.Store
	if store == nil {
		store = NewTokenStore("")
	}
	if opts.MDNSWait <= 0 {
		opts.MDNSWait = 450 * time.Millisecond
	}
	if opts.ClientName == "" {
		opts.ClientName = "LoopCtrl Desktop"
	}
	eps := make([]string, 0, len(opts.Endpoints))
	for _, ep := range opts.Endpoints {
		if norm := strings.TrimSpace(ep); norm != "" {
			eps = append(eps, normalizeBaseURL(norm))
		}
	}
	return &Provider{
		opts:      opts,
		store:     store,
		endpoints: eps,
		lanHints:  make(map[string][]string),
		bestRoute: make(map[string]routeCandidate),
		devices:   make(map[string]*Device),
	}
}

func (p *Provider) Name() string { return "loopctrl" }

// AddEndpoint registers an explicit phone endpoint (USB forward, LAN ip:port, Tailnet IP, or Relay URL).
func (p *Provider) AddEndpoint(endpoint string) {
	norm := normalizeBaseURL(endpoint)
	p.mu.Lock()
	defer p.mu.Unlock()
	if !slices.Contains(p.endpoints, norm) {
		p.endpoints = append(p.endpoints, norm)
	}
}

// UpdateLANHints records LAN host:port addresses announced in a Relay stream's STATE.lan
// so the provider can upgrade to direct LAN if reachable.
func (p *Provider) UpdateLANHints(deviceID string, addrs []string) {
	if deviceID == "" {
		return
	}
	norm := make([]string, 0, len(addrs))
	for _, a := range addrs {
		if strings.TrimSpace(a) != "" {
			norm = append(norm, normalizeBaseURL(a))
		}
	}
	p.mu.Lock()
	p.lanHints[deviceID] = norm
	p.mu.Unlock()
}

// Discover probes configured endpoints, mDNS _loopctrl._tcp.local (when enabled),
// and Relay devices, deduplicating by device_id with priority USB > LAN > Tailnet > Relay.
func (p *Provider) Discover(ctx context.Context) ([]driver.Info, error) {
	p.mu.Lock()
	eps := slices.Clone(p.endpoints)
	hints := make(map[string][]string, len(p.lanHints))
	for k, v := range p.lanHints {
		hints[k] = slices.Clone(v)
	}
	p.mu.Unlock()

	byDevice := make(map[string][]routeCandidate)
	addCandidate := func(devID string, c routeCandidate) {
		byDevice[devID] = append(byDevice[devID], c)
	}

	if p.opts.EnableMDNS {
		for _, ep := range scanMDNS(p.opts.MDNSWait) {
			if !slices.Contains(eps, ep) {
				eps = append(eps, ep)
			}
		}
	}

	// Probe direct endpoints (USB, LAN, Tailnet, explicit device URLs).
	for _, ep := range eps {
		tr := classifyEndpoint(ep, p.opts.Relay)
		cl := p.newClient(ep, tr, nil)
		probeCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		who, err := cl.Whoami(probeCtx)
		cancel()
		if err != nil {
			continue
		}
		key, _, hasKey := p.store.LoadKey(who.DeviceID)
		state := driver.StateOnline
		detail := ""
		if !hasKey {
			state = driver.StateUnauthorized
			detail = "Needs pairing approval on phone"
		} else {
			cl.SetPairingKey(key)
		}
		addCandidate(who.DeviceID, routeCandidate{
			transport: tr,
			endpoint:  ep,
			name:      who.Name,
			online:    true,
			state:     state,
			detail:    detail,
		})
	}

	// Probe LAN hints announced by already-connected Relay streams.
	for devID, lanList := range hints {
		for _, ep := range lanList {
			cl := p.newClient(ep, driver.TransportLAN, nil)
			probeCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
			who, err := cl.Whoami(probeCtx)
			cancel()
			if err != nil || who.DeviceID != devID {
				continue
			}
			_, _, hasKey := p.store.LoadKey(devID)
			st := driver.StateOnline
			detail := ""
			if !hasKey {
				st = driver.StateUnauthorized
				detail = "Needs pairing approval on phone"
			}
			addCandidate(devID, routeCandidate{
				transport: driver.TransportLAN,
				endpoint:  ep,
				name:      who.Name,
				online:    true,
				state:     st,
				detail:    detail,
			})
		}
	}

	// Query enrolled devices from self-hosted Relay if configured.
	if p.opts.Relay != nil {
		relayCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
		rDevs, err := p.opts.Relay.ListDevices(relayCtx)
		cancel()
		if err == nil {
			for _, rd := range rDevs {
				if rd.PublicURL == "" {
					continue
				}
				ep := normalizeBaseURL(rd.PublicURL)
				st := driver.StateOffline
				detail := "Relay tunnel offline"
				if rd.Online {
					_, _, hasKey := p.store.LoadKey(rd.DeviceID)
					if hasKey {
						st = driver.StateOnline
						detail = ""
					} else {
						st = driver.StateUnauthorized
						detail = "Needs pairing (or pre-approved operator key)"
					}
				}
				addCandidate(rd.DeviceID, routeCandidate{
					transport: driver.TransportRelay,
					endpoint:  ep,
					name:      rd.Name,
					online:    rd.Online,
					state:     st,
					detail:    detail,
				})
			}
		}
	}

	out := make([]driver.Info, 0, len(byDevice))
	p.mu.Lock()
	for devID, routes := range byDevice {
		best := pickBestRoute(routes)
		p.bestRoute[devID] = best
		out = append(out, driver.Info{
			ID:         devID,
			PhysicalID: devID,
			Platform:   driver.PlatformIOS,
			Name:       best.name,
			Transport:  best.transport,
			Endpoint:   best.endpoint,
			State:      best.state,
			Detail:     best.detail,
			Route:      "loopctrl-" + string(best.transport),
		})
	}
	p.mu.Unlock()

	slices.SortFunc(out, func(a, b driver.Info) int {
		return strings.Compare(a.ID, b.ID)
	})
	return out, nil
}

func pickBestRoute(routes []routeCandidate) routeCandidate {
	best := routes[0]
	for _, r := range routes[1:] {
		if routeScore(r) < routeScore(best) {
			best = r
		}
	}
	return best
}

func routeScore(c routeCandidate) int {
	score := c.transport.Priority() * 10
	if !c.online {
		score += 1000
	}
	if c.state == driver.StateUnauthorized {
		score += 5
	}
	return score
}

// Open returns a driver.Device for id, performing X25519 (or loopback plain)
// pairing automatically if no key is stored yet.
func (p *Provider) Open(ctx context.Context, id string) (driver.Device, error) {
	p.mu.Lock()
	route, ok := p.bestRoute[id]
	p.mu.Unlock()
	if !ok {
		if _, err := p.Discover(ctx); err != nil {
			return nil, err
		}
		p.mu.Lock()
		route, ok = p.bestRoute[id]
		p.mu.Unlock()
		if !ok {
			return nil, fmt.Errorf("loopctrl device %q not found", id)
		}
	}
	if !route.online {
		return nil, fmt.Errorf("%w: %s", driver.ErrOffline, route.detail)
	}

	key, _, hasKey := p.store.LoadKey(id)
	cl := p.newClient(route.endpoint, route.transport, key)
	if !hasKey {
		var priv *ecdh.PrivateKey
		if p.opts.PairPrivKey != nil {
			priv = p.opts.PairPrivKey
		} else if !(p.opts.AutoPairLoopback && isLoopbackURL(route.endpoint)) {
			var err error
			priv, err = GenerateX25519Key()
			if err != nil {
				return nil, err
			}
		}
		pairedKey, err := cl.Pair(ctx, p.opts.ClientName, priv)
		if err != nil {
			return nil, err
		}
		if err := p.store.SaveKey(id, route.name, route.endpoint, pairedKey); err != nil {
			return nil, err
		}
	}

	info := driver.Info{
		ID:         id,
		PhysicalID: id,
		Platform:   driver.PlatformIOS,
		Name:       route.name,
		Transport:  route.transport,
		Endpoint:   route.endpoint,
		State:      driver.StateOnline,
		Route:      "loopctrl-" + string(route.transport),
	}
	dev := NewDevice(info, cl)

	p.mu.Lock()
	p.devices[id] = dev
	p.mu.Unlock()
	return dev, nil
}

func (p *Provider) newClient(endpoint string, tr driver.TransportKind, key []byte) *Client {
	relayOrigin := ""
	if p.opts.Relay != nil {
		relayOrigin = p.opts.Relay.BaseURL()
	}
	return NewClient(ClientConfig{
		BaseURL:              endpoint,
		PairingKey:           key,
		ClientName:           p.opts.ClientName,
		TransportKind:        tr,
		RelayOrigin:          relayOrigin,
		CFAccessClientID:     p.opts.CFAccessClientID,
		CFAccessClientSecret: p.opts.CFAccessClientSecret,
		HTTPClient:           p.opts.HTTPClient,
	})
}

func classifyEndpoint(rawURL string, relay *RelayClient) driver.TransportKind {
	u, err := url.Parse(rawURL)
	if err != nil {
		return driver.TransportLAN
	}
	host := u.Hostname()
	if relay != nil && u.Scheme == "https" {
		if ro := relay.Origin(); ro != "" {
			if strings.HasSuffix(strings.ToLower(host), strings.Split(ro, ":")[0]) || normalizeOrigin(rawURL) == ro {
				return driver.TransportRelay
			}
		}
	}
	if u.Scheme == "https" {
		return driver.TransportRelay
	}
	if host == "localhost" {
		return driver.TransportUSB
	}
	if addr, err := netip.ParseAddr(host); err == nil {
		if addr.IsLoopback() {
			return driver.TransportUSB
		}
		// Tailscale/Headscale CGNAT (100.64.0.0/10) or fd7a:115c:a1e0::/48.
		cgnat := netip.MustParsePrefix("100.64.0.0/10")
		tsULA := netip.MustParsePrefix("fd7a:115c:a1e0::/48")
		if cgnat.Contains(addr) || tsULA.Contains(addr) {
			return driver.TransportTailnet
		}
	}
	return driver.TransportLAN
}

func isLoopbackURL(rawURL string) bool {
	u, err := url.Parse(rawURL)
	if err != nil {
		return false
	}
	h := u.Hostname()
	if h == "localhost" {
		return true
	}
	addr, err := netip.ParseAddr(h)
	return err == nil && addr.IsLoopback()
}

// scanMDNS sends a lightweight unicast-response mDNS PTR query for _loopctrl._tcp.local.
func scanMDNS(wait time.Duration) []string {
	pkt := []byte{
		0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0,
		9, '_', 'l', 'o', 'o', 'p', 'c', 't', 'r', 'l',
		4, '_', 't', 'c', 'p',
		5, 'l', 'o', 'c', 'a', 'l', 0,
		0, 12, 0, 1,
	}
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero, Port: 0})
	if err != nil {
		return nil
	}
	defer conn.Close()
	_, _ = conn.WriteToUDP(pkt, &net.UDPAddr{IP: net.IPv4(224, 0, 0, 251), Port: 5353})

	deadline := time.Now().Add(wait)
	_ = conn.SetReadDeadline(deadline)

	srvTarget := map[string]struct {
		target string
		port   uint16
	}{}
	addrs := map[string]string{}
	buf := make([]byte, 4096)

	for time.Now().Before(deadline) {
		n, _, err := conn.ReadFromUDP(buf)
		if err != nil {
			break
		}
		parseMDNSPacket(buf[:n], srvTarget, addrs)
	}

	var out []string
	for _, s := range srvTarget {
		if ip, ok := addrs[s.target]; ok && s.port > 0 {
			out = append(out, fmt.Sprintf("http://%s:%d", ip, s.port))
		}
	}
	return out
}

func parseMDNSPacket(msg []byte, srv map[string]struct {
	target string
	port   uint16
}, addrs map[string]string) {
	if len(msg) < 12 {
		return
	}
	qd := int(binary.BigEndian.Uint16(msg[4:6]))
	an := int(binary.BigEndian.Uint16(msg[6:8]))
	ns := int(binary.BigEndian.Uint16(msg[8:10]))
	ar := int(binary.BigEndian.Uint16(msg[10:12]))

	off := 12
	for range qd {
		_, next, ok := readDNSName(msg, off)
		if !ok || next+4 > len(msg) {
			return
		}
		off = next + 4
	}
	for range an + ns + ar {
		name, next, ok := readDNSName(msg, off)
		if !ok || next+10 > len(msg) {
			return
		}
		rtype := binary.BigEndian.Uint16(msg[next : next+2])
		rdlen := int(binary.BigEndian.Uint16(msg[next+8 : next+10]))
		rdataAt := next + 10
		if rdataAt+rdlen > len(msg) {
			return
		}
		switch rtype {
		case 33: // SRV
			if rdlen >= 7 && strings.Contains(name, "._loopctrl._tcp.local") {
				port := binary.BigEndian.Uint16(msg[rdataAt+4 : rdataAt+6])
				target, _, ok := readDNSName(msg, rdataAt+6)
				if ok {
					srv[name] = struct {
						target string
						port   uint16
					}{target: target, port: port}
				}
			}
		case 1: // A
			if rdlen == 4 {
				ip := net.IP(msg[rdataAt : rdataAt+4]).String()
				if !strings.HasPrefix(ip, "169.254.") {
					addrs[name] = ip
				}
			}
		}
		off = rdataAt + rdlen
	}
}

func readDNSName(msg []byte, off int) (string, int, bool) {
	var parts []string
	jumped := false
	nextOff := 0
	for hops := 0; hops < 64 && off < len(msg); hops++ {
		l := int(msg[off])
		if l == 0 {
			if !jumped {
				nextOff = off + 1
			}
			return strings.Join(parts, "."), nextOff, true
		}
		if (l & 0xC0) == 0xC0 {
			if off+1 >= len(msg) {
				return "", 0, false
			}
			ptr := int(l&0x3F)<<8 | int(msg[off+1])
			if !jumped {
				nextOff = off + 2
				jumped = true
			}
			off = ptr
			continue
		}
		off++
		if off+l > len(msg) {
			return "", 0, false
		}
		parts = append(parts, string(msg[off:off+l]))
		off += l
	}
	return "", 0, false
}
