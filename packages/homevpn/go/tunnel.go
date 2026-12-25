// Package main is the VPN inside SSH Sync: WireGuard with its own small
// network stack, so only connections the app itself opens go through it. The
// operating system never sees a VPN: no permission, no driver, no routes.
//
// The app reaches it over a listener on 127.0.0.1. Other programs on the
// device can reach that listener too, so every connection starts with a
// secret only the app was given; see serve.
package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/curve25519"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

// Config is one device's side of the tunnel. Endpoint is an address, not a
// name: Go's own name lookup doesn't work inside an Android app, so the app
// looks it up.
type Config struct {
	PrivateKey   string   `json:"private_key"`
	PublicKey    string   `json:"public_key"` // the other end's
	PresharedKey string   `json:"preshared_key"`
	Endpoint     string   `json:"endpoint"`
	Addresses    []string `json:"addresses"`
	DNS          []string `json:"dns"`
	Networks     []string `json:"networks"`
	MTU          int      `json:"mtu"`
	Keepalive    int      `json:"keepalive"`

	// Shared: another device has the same key. See watch.
	Shared bool `json:"shared"`
}

// Status is what the app shows and decides on. Times are in milliseconds
// ago; -1 means never.
type Status struct {
	Handshake int64 `json:"handshake"`
	Idle      int64 `json:"idle"`
	Silent    int64 `json:"silent"`
	Open      int   `json:"open"`
	Taken     bool  `json:"taken"`
	Rx        int64 `json:"rx"`
	Tx        int64 `json:"tx"`
}

// Timings, variables so that tests need not wait for minutes.
var (
	// A shared tunnel that hears nothing back for this long stops. Above the
	// 10 seconds after which the other end has to say something at the
	// latest, and below the 15 after which WireGuard here would shake hands
	// again by itself, and so take the connection back from the other device.
	takenAfter = 12500 * time.Millisecond
	// Before that, ask a few times, in case only that one answer got lost.
	askAfter = 10500 * time.Millisecond
	// A tunnel started this recently is the newer one of the two and may
	// take the connection back, once.
	newerFor = 3 * time.Minute
	// How long to wait for the other end's first answer.
	answerWithin = 10 * time.Second
	dialWithin   = 20 * time.Second
	checkEvery   = 500 * time.Millisecond
)

// Why a connection could not be made. The app turns these into words.
const (
	failNoAnswer = "no_answer" // the VPN's other end is silent
	failTaken    = "taken"     // another device uses the same key
	failName     = "name"      // unknown name
	failRefused  = "refused"   // nothing listens there
	failTimeout  = "timeout"   // the VPN works, the machine is silent
	failOther    = "failed"
	failClosed   = "closed"
)

type Tunnel struct {
	Port  int
	Token string

	dev   *device.Device
	meter *meter
	net   *netstack.Net
	ln    net.Listener

	mu      sync.Mutex
	conns   map[net.Conn]struct{}
	results map[string]string
	open    int
	lastUse time.Time
	started time.Time
	shared  bool
	retaken bool
	taken   bool
	closed  bool
	stop    chan struct{}
	peer    string
	hsSeen  time.Time // last handshake
	rx, tx  int64
	asked   []netip.Addr // who to ask for a sign of life
}

func key(name, b64 string) (string, error) {
	b, err := base64.StdEncoding.DecodeString(strings.TrimSpace(b64))
	if err != nil || len(b) != 32 {
		return "", errors.New("bad " + name)
	}
	return hex.EncodeToString(b), nil
}

func addrs(name string, list []string) ([]netip.Addr, error) {
	var out []netip.Addr
	for _, s := range list {
		s = strings.TrimSpace(s)
		if i := strings.IndexByte(s, '/'); i >= 0 {
			s = s[:i]
		}
		a, err := netip.ParseAddr(s)
		if err != nil {
			return nil, errors.New("bad " + name)
		}
		out = append(out, a.Unmap())
	}
	return out, nil
}

// Start brings the tunnel up. The app does so only when a
// connection needs it.
// Errors never contain a key.
func Start(c Config) (*Tunnel, error) {
	private, err := key("private key", c.PrivateKey)
	if err != nil {
		return nil, err
	}
	public, err := key("public key", c.PublicKey)
	if err != nil {
		return nil, err
	}
	local, err := addrs("address", c.Addresses)
	if err != nil {
		return nil, err
	}
	if len(local) == 0 {
		return nil, errors.New("bad address")
	}
	dns, err := addrs("dns", c.DNS)
	if err != nil {
		return nil, err
	}
	endpoint, err := netip.ParseAddrPort(c.Endpoint)
	if err != nil {
		return nil, errors.New("bad endpoint")
	}
	mtu := c.MTU
	if mtu == 0 {
		mtu = 1420
	}
	if mtu < 576 || mtu > 1500 {
		return nil, errors.New("bad mtu")
	}

	var uapi strings.Builder
	fmt.Fprintf(&uapi, "private_key=%s\npublic_key=%s\n", private, public)
	if c.PresharedKey != "" {
		psk, err := key("preshared key", c.PresharedKey)
		if err != nil {
			return nil, err
		}
		fmt.Fprintf(&uapi, "preshared_key=%s\n", psk)
	}
	fmt.Fprintf(&uapi, "endpoint=%s\n", endpoint)
	if !c.Shared && c.Keepalive > 0 && c.Keepalive <= 65535 {
		fmt.Fprintf(&uapi, "persistent_keepalive_interval=%d\n", c.Keepalive)
	}
	if len(c.Networks) == 0 {
		return nil, errors.New("bad network")
	}
	for _, n := range c.Networks {
		p, err := netip.ParsePrefix(strings.TrimSpace(n))
		if err != nil {
			return nil, errors.New("bad network")
		}
		fmt.Fprintf(&uapi, "allowed_ip=%s\n", p.Masked())
	}

	tun, stack, err := netstack.CreateNetTUN(local, dns, mtu)
	if err != nil {
		return nil, errors.New("no network stack")
	}
	// Silent: the library's own log lines name peers and addresses.
	m := &meter{Bind: conn.NewDefaultBind()}
	dev := device.NewDevice(tun, m, device.NewLogger(device.LogLevelSilent, ""))
	if err := dev.IpcSet(uapi.String()); err != nil {
		dev.Close()
		return nil, errors.New("bad settings")
	}
	if err := dev.Up(); err != nil {
		dev.Close()
		return nil, errors.New("no socket")
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		dev.Close()
		return nil, errors.New("no listener")
	}
	secret := make([]byte, 32)
	if _, err := rand.Read(secret); err != nil {
		ln.Close()
		dev.Close()
		return nil, errors.New("no randomness")
	}
	t := &Tunnel{
		Port: ln.Addr().(*net.TCPAddr).Port, Token: hex.EncodeToString(secret),
		dev: dev, meter: m, net: stack, asked: dns, ln: ln, conns: map[net.Conn]struct{}{}, results: map[string]string{},
		started: time.Now(), lastUse: time.Now(), shared: c.Shared,
		stop: make(chan struct{}), peer: public,
	}
	go t.accept()
	go t.watch()
	return t, nil
}

// Close ends the tunnel and every connection in it.
func (t *Tunnel) Close() {
	t.mu.Lock()
	if t.closed {
		t.mu.Unlock()
		return
	}
	t.closed = true
	close(t.stop)
	for c := range t.conns {
		c.Close()
	}
	t.mu.Unlock()
	t.ln.Close()
	t.dev.Close()
}

// SetEndpoint moves the other end, after its address changed.
func (t *Tunnel) SetEndpoint(s string) error {
	e, err := netip.ParseAddrPort(s)
	if err != nil {
		return errors.New("bad endpoint")
	}
	if t.gone() {
		return errors.New(failClosed)
	}
	return t.dev.IpcSet(fmt.Sprintf("public_key=%s\nupdate_only=true\nendpoint=%s\n", t.peer, e))
}

// SetShared is for when another device starts or stops using the same key.
func (t *Tunnel) SetShared(shared bool, keepalive int) {
	if t.gone() {
		return
	}
	if shared {
		keepalive = 0
	}
	t.mu.Lock()
	t.shared = shared
	t.mu.Unlock()
	t.dev.IpcSet(fmt.Sprintf("public_key=%s\nupdate_only=true\npersistent_keepalive_interval=%d\n", t.peer, keepalive))
}

func (t *Tunnel) gone() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.closed
}

func (t *Tunnel) Status() Status {
	t.poll()
	t.mu.Lock()
	defer t.mu.Unlock()
	ago := func(at time.Time) int64 {
		if at.IsZero() {
			return -1
		}
		return max(0, time.Since(at).Milliseconds())
	}
	s := Status{Handshake: ago(t.hsSeen), Idle: ago(t.lastUse), Silent: -1,
		Open: t.open, Taken: t.taken, Rx: t.rx, Tx: t.tx}
	if t.open > 0 {
		s.Idle = 0
	}
	if d := t.meter.silentFor(); d > 0 {
		s.Silent = d.Milliseconds()
	}
	return s
}

// poll reads the counters. The library's report also holds the private key,
// so only the lines needed are looked at and nothing of it is kept.
func (t *Tunnel) poll() {
	if t.gone() {
		return
	}
	r, w := io.Pipe()
	go func() { w.CloseWithError(t.dev.IpcGetOperation(w)) }()
	var sec, nsec, rx, tx int64
	for sc := bufio.NewScanner(r); sc.Scan(); {
		k, v, _ := strings.Cut(sc.Text(), "=")
		n, _ := strconv.ParseInt(v, 10, 64)
		switch k {
		case "last_handshake_time_sec":
			sec = n
		case "last_handshake_time_nsec":
			nsec = n
		case "rx_bytes":
			rx = n
		case "tx_bytes":
			tx = n
		}
	}
	r.Close()
	t.mu.Lock()
	defer t.mu.Unlock()
	if sec != 0 {
		t.hsSeen = time.Unix(sec, nsec)
	}
	t.rx, t.tx = rx, tx
}

// watch notices when another device with the same key has taken over.
//
// The other end knows one address per key: the one that spoke last. When a
// second device connects, this one hears nothing any more. Left alone,
// WireGuard would shake hands again and take the connection back, the other
// device would do the same, and neither could be used. So a shared tunnel
// that goes quiet stops, and stays stopped until the user turns it on again.
// The device that connected last may take the connection back once, in case
// the older one got a word in before it noticed: that settles it on the
// newer one.
//
// Lost signal looks the same from here, so the app only says that another
// device may be the reason.
func (t *Tunnel) watch() {
	tick := time.NewTicker(checkEvery)
	defer tick.Stop()
	for {
		select {
		case <-t.stop:
			return
		case <-tick.C:
		}
		t.mu.Lock()
		shared, newer := t.shared, !t.retaken && time.Since(t.started) < newerFor
		t.mu.Unlock()
		silent := t.meter.silentFor()
		if !shared || !t.meter.hasHeard() || silent < askAfter {
			continue
		}
		if silent < takenAfter {
			t.askForLife()
			continue
		}
		t.mu.Lock()
		if newer {
			t.retaken = true
			t.mu.Unlock()
			t.meter.restart()
			t.shakeHands()
			continue
		}
		t.taken = true
		t.mu.Unlock()
		t.Close()
		return
	}
}

// askForLife pings the machines last talked to. Any answer will do.
func (t *Tunnel) askForLife() {
	t.mu.Lock()
	list := t.asked
	t.mu.Unlock()
	for _, a := range list {
		c, err := t.net.DialPingAddr(netip.Addr{}, a)
		if err != nil {
			continue
		}
		var echo []byte
		if a.Is4() {
			echo = []byte{8, 0, 0, 0, 0, 0, 0, 1}
		} else {
			echo = []byte{128, 0, 0, 0, 0, 0, 0, 1}
		}
		c.Write(echo)
		c.Close()
	}
}

func (t *Tunnel) shakeHands() {
	b, err := hex.DecodeString(t.peer)
	if err != nil {
		return
	}
	var pk device.NoisePublicKey
	copy(pk[:], b)
	if p := t.dev.LookupPeer(pk); p != nil {
		p.SendHandshakeInitiation(false)
	}
}

func (t *Tunnel) accept() {
	for {
		c, err := t.ln.Accept()
		if err != nil {
			return
		}
		go t.serve(c)
	}
}

func (t *Tunnel) track(c net.Conn, on bool) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	if on {
		if t.closed {
			return false
		}
		t.conns[c] = struct{}{}
	} else {
		delete(t.conns, c)
	}
	return true
}

func (t *Tunnel) use(n int) {
	t.mu.Lock()
	t.open += n
	t.lastUse = time.Now()
	t.mu.Unlock()
}

// serve handles one connection from the app. It sends the token (64
// characters), a ticket of its own choosing (16 characters), a two-byte
// length and "host:port", and asks Result what came of the ticket. Nothing is
// sent back here, so what the app holds is an untouched connection to the
// other machine, which it can start TLS on. A failed one is closed.
func (t *Tunnel) serve(c net.Conn) {
	defer c.Close()
	if !t.track(c, true) {
		return
	}
	defer t.track(c, false)

	c.SetReadDeadline(time.Now().Add(5 * time.Second))
	head := make([]byte, 82)
	if _, err := io.ReadFull(c, head); err != nil {
		return
	}
	if subtle.ConstantTimeCompare(head[:64], []byte(t.Token)) != 1 {
		return
	}
	ticket := string(head[64:80])
	target := make([]byte, binary.BigEndian.Uint16(head[80:]))
	if len(target) > 300 {
		return
	}
	if _, err := io.ReadFull(c, target); err != nil {
		return
	}
	c.SetReadDeadline(time.Time{})

	t.use(1)
	defer t.use(-1)
	far, why := t.dial(string(target))
	if far != nil {
		defer far.Close()
		if !t.track(far, true) {
			why = t.stopped()
		}
		defer t.track(far, false)
	}
	t.mu.Lock()
	t.results[ticket] = why
	t.mu.Unlock()
	// Not asked for: the app gave up on it.
	time.AfterFunc(time.Minute, func() { t.Result(ticket) })
	if why == "" {
		relay(c, far)
	}
}

// Result tells what came of a connection, once: whether it is known yet, and
// if so an empty string or one of the fail words.
func (t *Tunnel) Result(ticket string) (known bool, why string) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if why, known = t.results[ticket]; known {
		delete(t.results, ticket)
		return true, why
	}
	if t.taken {
		return true, failTaken
	}
	return t.closed, failClosed
}

type halfCloser interface{ CloseWrite() error }

// relay copies both ways and passes on each side's end separately.
func relay(a, b net.Conn) {
	done := make(chan struct{}, 2)
	pipe := func(dst, src net.Conn) {
		_, err := io.Copy(dst, src)
		if h, ok := dst.(halfCloser); ok && err == nil {
			h.CloseWrite()
		} else {
			dst.Close()
			src.Close()
		}
		done <- struct{}{}
	}
	go pipe(a, b)
	pipe(b, a)
	<-done
	<-done
}

func (t *Tunnel) dial(target string) (net.Conn, string) {
	host, _, err := net.SplitHostPort(target)
	if err != nil {
		return nil, failOther
	}
	ctx, cancel := context.WithTimeout(context.Background(), dialWithin)
	defer cancel()
	type result struct {
		c   net.Conn
		err error
	}
	got := make(chan result, 1)
	before := t.Status()
	go func() {
		c, err := t.net.DialContext(ctx, "tcp", target)
		got <- result{c, err}
	}()
	late := func() {
		cancel()
		go func() {
			if r := <-got; r.c != nil {
				r.c.Close()
			}
		}()
	}
	tick := time.NewTicker(200 * time.Millisecond)
	defer tick.Stop()
	begun := time.Now()
	for {
		select {
		case r := <-got:
			if r.err == nil {
				t.talkedTo(r.c.RemoteAddr())
				return r.c, ""
			}
			return nil, t.why(ctx, host, before, r.err)
		case <-t.stop:
			late()
			return nil, t.stopped()
		case <-tick.C:
			// Say soon that the VPN itself is what doesn't answer.
			if time.Since(begun) >= answerWithin && !t.answered(before) {
				late()
				return nil, failNoAnswer
			}
		}
	}
}

func (t *Tunnel) talkedTo(a net.Addr) {
	ap, err := netip.ParseAddrPort(a.String())
	if err != nil {
		return
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if !slices.Contains(t.asked, ap.Addr()) {
		// The newest three: a DNS server or an older machine may be down.
		t.asked = append([]netip.Addr{ap.Addr()}, t.asked[:min(2, len(t.asked))]...)
	}
}

func (t *Tunnel) stopped() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.taken {
		return failTaken
	}
	return failClosed
}

// answered: has anything come from the other end since before?
func (t *Tunnel) answered(before Status) bool { return t.Status().Rx > before.Rx }

func (t *Tunnel) why(ctx context.Context, host string, before Status, err error) string {
	if t.gone() {
		return t.stopped()
	}
	if !t.answered(before) {
		return failNoAnswer
	}
	var dns *net.DNSError
	if errors.As(err, &dns) {
		return failName
	}
	if _, perr := netip.ParseAddr(host); perr != nil && strings.Contains(err.Error(), "no such host") {
		return failName
	}
	if ctx.Err() != nil {
		return failTimeout
	}
	if strings.Contains(err.Error(), "refused") {
		return failRefused
	}
	if strings.Contains(err.Error(), "timed out") || strings.Contains(err.Error(), "timeout") {
		return failTimeout
	}
	return failOther
}

// Keys makes a key pair, or finds the public key of an existing private one.
func Keys(private string) (priv, pub string, err error) {
	b := make([]byte, 32)
	if private == "" {
		if _, err := rand.Read(b); err != nil {
			return "", "", errors.New("no randomness")
		}
		b[0] &= 248
		b[31] = b[31]&127 | 64
	} else {
		b, err = base64.StdEncoding.DecodeString(strings.TrimSpace(private))
		if err != nil || len(b) != 32 {
			return "", "", errors.New("bad private key")
		}
	}
	p, err := curve25519.X25519(b, curve25519.Basepoint)
	if err != nil {
		return "", "", errors.New("bad private key")
	}
	return base64.StdEncoding.EncodeToString(b), base64.StdEncoding.EncodeToString(p), nil
}
