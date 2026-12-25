package main

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

// Documentation addresses (RFC 5737), nobody's network.
const homeAddr = "192.0.2.1"

func base64Of(b []byte) string { return base64.StdEncoding.EncodeToString(b) }

// home is the far end: WireGuard with an echo server on port 7, a server
// that hangs up on port 9 and names on port 53.
type home struct {
	dev  *device.Device
	port int
	pub  string
}

func hexKey(t *testing.T, b64 string) string {
	k, err := key("key", b64)
	if err != nil {
		t.Fatal(err)
	}
	return k
}

func startHome(t *testing.T, psk string, peers map[string]string) *home {
	t.Helper()
	priv, pub, err := Keys("")
	if err != nil {
		t.Fatal(err)
	}
	tun, stack, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr(homeAddr)}, nil, 1420)
	if err != nil {
		t.Fatal(err)
	}
	dev := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelSilent, ""))
	free, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := free.LocalAddr().(*net.UDPAddr).Port
	free.Close()
	conf := fmt.Sprintf("private_key=%s\nlisten_port=%d\n", hexKey(t, priv), port)
	for p, a := range peers {
		conf += "public_key=" + hexKey(t, p) + "\n"
		if psk != "" {
			conf += "preshared_key=" + hexKey(t, psk) + "\n"
		}
		conf += "allowed_ip=" + a + "/32\n"
	}
	if err := dev.IpcSet(conf); err != nil {
		t.Fatal(err)
	}
	if err := dev.Up(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(dev.Close)
	echo, err := stack.ListenTCP(&net.TCPAddr{Port: 7})
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		for {
			c, err := echo.Accept()
			if err != nil {
				return
			}
			go func() { io.Copy(c, c); c.Close() }()
		}
	}()
	names, err := stack.ListenUDP(&net.UDPAddr{Port: 53})
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		b := make([]byte, 1500)
		for {
			n, from, err := names.ReadFrom(b)
			if err != nil {
				return
			}
			var m dnsmessage.Message
			if m.Unpack(b[:n]) != nil {
				continue
			}
			m.Response, m.RecursionAvailable = true, true
			m.Additionals = nil
			q := m.Questions[0]
			if q.Name.String() != "box.home.test." {
				m.RCode = dnsmessage.RCodeNameError
			} else if q.Type == dnsmessage.TypeA {
				m.Answers = []dnsmessage.Resource{{
					Header: dnsmessage.ResourceHeader{Name: q.Name, Type: q.Type, Class: q.Class, TTL: 60},
					Body:   &dnsmessage.AResource{A: netip.MustParseAddr(homeAddr).As4()}}}
			}
			out, _ := m.Pack()
			names.WriteTo(out, from)
		}
	}()
	return &home{dev, port, pub}
}

func (h *home) config(priv, addr string) Config {
	return Config{PrivateKey: priv, PublicKey: h.pub, Endpoint: fmt.Sprintf("127.0.0.1:%d", h.port),
		Addresses: []string{addr + "/32"}, DNS: []string{homeAddr}, Networks: []string{"192.0.2.0/24"}, Keepalive: 25}
}

func start(t *testing.T, c Config) *Tunnel {
	t.Helper()
	tn, err := Start(c)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(tn.Close)
	return tn
}

func ask(t *testing.T, tn *Tunnel, token, target string) (net.Conn, string) {
	t.Helper()
	c, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", tn.Port))
	if err != nil {
		return nil, "listener"
	}
	t.Cleanup(func() { c.Close() })
	ticket := fmt.Sprintf("%016d", tickets.Add(1))
	head := binary.BigEndian.AppendUint16([]byte(token+ticket), uint16(len(target)))
	c.Write(append(head, target...))
	for begun := time.Now(); time.Since(begun) < 40*time.Second; time.Sleep(20 * time.Millisecond) {
		if known, why := tn.Result(ticket); known {
			if why == "" {
				c.SetReadDeadline(time.Time{})
				return c, ""
			}
			c.SetReadDeadline(time.Now().Add(time.Second))
			if _, err := c.Read(make([]byte, 1)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
				t.Error("a failed connection stayed open:", err)
			}
			return nil, why
		}
		if token != tn.Token {
			c.SetReadDeadline(time.Now().Add(time.Second))
			if _, err := c.Read(make([]byte, 1)); err != nil && !errors.Is(err, os.ErrDeadlineExceeded) {
				return nil, "hung up"
			}
		}
	}
	return nil, "no result"
}

var tickets atomic.Int64

func echoes(c net.Conn, text string) bool {
	if _, err := c.Write([]byte(text)); err != nil {
		return false
	}
	b := make([]byte, len(text))
	c.SetReadDeadline(time.Now().Add(3 * time.Second))
	_, err := io.ReadFull(c, b)
	return err == nil && string(b) == text
}

func newKeys(t *testing.T) (priv, pub string) {
	priv, pub, err := Keys("")
	if err != nil {
		t.Fatal(err)
	}
	return
}

func TestKeysMatchTheStandard(t *testing.T) {
	// The public key as OpenSSL works it out.
	enc := func(h string) string {
		b, _ := hex.DecodeString(h)
		return base64Of(b)
	}
	_, pub, err := Keys(enc("77076d0a7318a57d3c16c17251b26645df4c2f92ebc0992ac177fba51db92c2a"))
	if err != nil || pub != enc("f8a9535a2d2ff605e8e144d54f4ef5c62313a2055dbb21fddd3fd9c299eb015d") {
		t.Fatal(pub, err)
	}
	if _, _, err := Keys("nonsense"); err == nil {
		t.Fatal("took a bad key")
	}
}

func TestCarriesData(t *testing.T) {
	t.Parallel()
	priv, pub := newKeys(t)
	psk, _ := newKeys(t)
	h := startHome(t, psk, map[string]string{pub: "192.0.2.10"})
	c := h.config(priv, "192.0.2.10")
	c.PresharedKey = psk
	tn := start(t, c)

	for _, target := range []string{homeAddr + ":7", "box.home.test:7"} {
		far, why := ask(t, tn, tn.Token, target)
		if why != "" {
			t.Fatal(target, why)
		}
		big := bytes.Repeat([]byte("0123456789abcdef"), 1<<16) // 1 MB
		go func() { far.Write(big); far.(*net.TCPConn).CloseWrite() }()
		got, err := io.ReadAll(far)
		if err != nil || !bytes.Equal(got, big) {
			t.Fatal(target, "came back different", len(got), err)
		}
	}
	if _, why := ask(t, tn, tn.Token, homeAddr+":9"); why != failRefused {
		t.Fatal("refused:", why)
	}
	if _, why := ask(t, tn, tn.Token, "other.home.test:7"); why != failName {
		t.Fatal("name:", why)
	}
	s := tn.Status()
	if s.Handshake < 0 || s.Rx == 0 || s.Taken {
		t.Fatal(s)
	}
	open, why := ask(t, tn, tn.Token, homeAddr+":7")
	if why != "" || tn.Status().Open == 0 {
		t.Fatal(why)
	}
	tn.Close()
	if echoes(open, "x") {
		t.Fatal("a connection outlived the tunnel")
	}
}

func TestNeedsTheToken(t *testing.T) {
	t.Parallel()
	priv, pub := newKeys(t)
	h := startHome(t, "", map[string]string{pub: "192.0.2.10"})
	c := h.config(priv, "192.0.2.10")
	c.Keepalive = 0
	tn := start(t, c)
	for _, token := range []string{strings.Repeat("0", 64), tn.Token[:63] + "x"} {
		if _, why := ask(t, tn, token, homeAddr+":7"); why != "hung up" {
			t.Fatal(why)
		}
	}
	if tn.Status().Tx != 0 {
		t.Fatal("sent something for a stranger")
	}
}

func TestSaysWhenHomeIsSilent(t *testing.T) {
	t.Parallel()
	priv, _ := newKeys(t)
	h := startHome(t, "", nil) // doesn't know this device
	tn := start(t, h.config(priv, "192.0.2.10"))
	begun := time.Now()
	if _, why := ask(t, tn, tn.Token, homeAddr+":7"); why != failNoAnswer {
		t.Fatal(why)
	}
	if d := time.Since(begun); d > 13*time.Second {
		t.Fatal("took", d)
	}
	if s := tn.Status(); s.Silent < 0 || s.Taken {
		t.Fatal(s)
	}
}

func TestFollowsANewAddress(t *testing.T) {
	t.Parallel()
	priv, pub := newKeys(t)
	h := startHome(t, "", map[string]string{pub: "192.0.2.10"})
	c := h.config(priv, "192.0.2.10")
	good := c.Endpoint
	c.Endpoint = "127.0.0.1:9"
	tn := start(t, c)
	if err := tn.SetEndpoint("nonsense"); err == nil {
		t.Fatal("took a bad address")
	}
	if err := tn.SetEndpoint(good); err != nil {
		t.Fatal(err)
	}
	if _, why := ask(t, tn, tn.Token, homeAddr+":7"); why != "" {
		t.Fatal(why)
	}
}

func TestBadSettingsNameNoKey(t *testing.T) {
	priv, pub := newKeys(t)
	good := Config{PrivateKey: priv, PublicKey: pub, Endpoint: "127.0.0.1:1", Addresses: []string{"192.0.2.2"}, Networks: []string{"192.0.2.0/24"}}
	for name, spoil := range map[string]func(*Config){
		"private": func(c *Config) { c.PrivateKey += "x" }, "public": func(c *Config) { c.PublicKey = "" },
		"psk": func(c *Config) { c.PresharedKey = "x" }, "endpoint": func(c *Config) { c.Endpoint = "home.test:1" },
		"address": func(c *Config) { c.Addresses = nil }, "networks": func(c *Config) { c.Networks = []string{"x"} },
		"none": func(c *Config) { c.Networks = nil }, "mtu": func(c *Config) { c.MTU = 9 }, "dns": func(c *Config) { c.DNS = []string{"x"} },
	} {
		c := good
		spoil(&c)
		tn, err := Start(c)
		if err == nil {
			tn.Close()
			t.Fatal(name, "was taken")
		}
		if strings.Contains(err.Error(), priv[:10]) {
			t.Fatal(name, "shows the key")
		}
	}
}

func TestStatusHasNoSecrets(t *testing.T) {
	priv, pub := newKeys(t)
	h := startHome(t, "", map[string]string{pub: "192.0.2.10"})
	tn := start(t, h.config(priv, "192.0.2.10"))
	b, _ := json.Marshal(tn.Status())
	for _, s := range []string{priv, hexKey(t, priv), tn.Token} {
		if strings.Contains(string(b), s) {
			t.Fatal("secret in the status")
		}
	}
}

// Two devices with one key: the one that connects last keeps the connection,
// the other stops by itself and stays stopped, and they don't take turns.
func TestLastDeviceTakesOver(t *testing.T) {
	t.Parallel()
	priv, pub := newKeys(t)
	h := startHome(t, "", map[string]string{pub: "192.0.2.10"})
	c := h.config(priv, "192.0.2.10")
	c.Shared = true

	first := start(t, c)
	first.mu.Lock()
	first.started = time.Now().Add(-time.Hour) // turned on long ago
	first.mu.Unlock()
	a, why := ask(t, first, first.Token, homeAddr+":7")
	if why != "" || !echoes(a, "one") {
		t.Fatal("first device", why)
	}

	time.Sleep(20 * time.Millisecond) // the other end refuses two handshakes stamped within 16 ms
	second := start(t, c)
	b, why := ask(t, second, second.Token, homeAddr+":7")
	if why != "" || !echoes(b, "two") {
		t.Fatal("second device", why)
	}
	a.Write([]byte("still here?")) // as an open session would

	first.askForLife() // must not count as an answer
	begun := time.Now()
	for !first.Status().Taken {
		if time.Since(begun) > 20*time.Second {
			t.Fatal("the first device never noticed")
		}
		time.Sleep(200 * time.Millisecond)
	}
	if _, why := ask(t, first, first.Token, homeAddr+":7"); why != "listener" {
		t.Fatal("the first device still takes connections:", why)
	}
	// Well past the point where WireGuard would shake hands again.
	for i := 0; i < 8; i++ {
		if !echoes(b, fmt.Sprint("three", i)) {
			t.Fatal("the second device lost its connection", second.Status())
		}
		time.Sleep(time.Second)
	}
	if second.Status().Taken {
		t.Fatal("the second device stopped too")
	}
}

// The older device got a word in just after the newer one connected, so the
// newer one hears nothing. It takes the connection back once.
func TestNewerDeviceWinsBack(t *testing.T) {
	t.Parallel()
	priv, pub := newKeys(t)
	h := startHome(t, "", map[string]string{pub: "192.0.2.10"})
	c := h.config(priv, "192.0.2.10")
	c.Shared = true
	newer := start(t, c)
	b, why := ask(t, newer, newer.Token, homeAddr+":7")
	if why != "" || !echoes(b, "one") {
		t.Fatal(why)
	}
	time.Sleep(20 * time.Millisecond)
	older := start(t, c) // shakes hands last, as if its key had just run out
	older.mu.Lock()
	older.started = time.Now().Add(-time.Hour)
	older.mu.Unlock()
	a, why := ask(t, older, older.Token, homeAddr+":7")
	if why != "" {
		t.Fatal(why)
	}
	stop := make(chan struct{})
	defer close(stop)
	for _, c := range []net.Conn{a, b} { // both have a session that says something now and then
		go func() {
			for {
				select {
				case <-stop:
					return
				case <-time.After(time.Second):
					c.Write([]byte("."))
				}
			}
		}()
		go io.Copy(io.Discard, c)
	}
	time.Sleep(20 * time.Millisecond)
	begun := time.Now()
	for !older.Status().Taken {
		if newer.Status().Taken {
			t.Fatal("the newer device gave up")
		}
		if time.Since(begun) > 40*time.Second {
			t.Fatal("never settled")
		}
		time.Sleep(200 * time.Millisecond)
	}
	time.Sleep(12 * time.Second)
	if s := newer.Status(); s.Taken || s.Silent > 5000 {
		t.Fatal("the newer device lost it after all", s)
	}
}

// A device with a key of its own waits through a dead spot.
func TestOwnKeyWaits(t *testing.T) {
	t.Parallel()
	priv, pub := newKeys(t)
	h := startHome(t, "", map[string]string{pub: "192.0.2.10"})
	tn := start(t, h.config(priv, "192.0.2.10"))
	c, why := ask(t, tn, tn.Token, homeAddr+":7")
	if why != "" {
		t.Fatal(why)
	}
	h.dev.Down()
	c.Write([]byte("hello"))
	time.Sleep(12 * time.Second)
	if s := tn.Status(); s.Taken || s.Silent < 0 {
		t.Fatal(s)
	}
	if err := h.dev.Up(); err != nil {
		t.Fatal(err)
	}
	// On a machine without IPv6 the library forgets its port when it closes.
	if err := h.dev.IpcSet(fmt.Sprintf("listen_port=%d\n", h.port)); err != nil {
		t.Fatal(err)
	}
	b := make([]byte, 5)
	// TCP waits longer after every try, so this can take half a minute.
	c.SetReadDeadline(time.Now().Add(55 * time.Second))
	if _, err := io.ReadFull(c, b); err != nil || string(b) != "hello" {
		t.Fatal("the session didn't survive:", err)
	}
}

// A shared setup with nobody else on it stays up, also when a session is
// quiet for longer than the limit.
func TestSharedStaysUp(t *testing.T) {
	t.Parallel()
	priv, pub := newKeys(t)
	h := startHome(t, "", map[string]string{pub: "192.0.2.10"})
	c := h.config(priv, "192.0.2.10")
	c.Shared = true
	tn := start(t, c)
	tn.mu.Lock()
	tn.started = time.Now().Add(-time.Hour)
	tn.mu.Unlock()
	far, why := ask(t, tn, tn.Token, homeAddr+":7")
	if why != "" || !echoes(far, "one") {
		t.Fatal(why)
	}
	time.Sleep(16 * time.Second)
	if !echoes(far, "two") || tn.Status().Taken {
		t.Fatal(tn.Status())
	}
	// Asking gets an answer, which would save it if the other end's own
	// sign of life got lost.
	tn.meter.restart()
	tn.askForLife()
	time.Sleep(500 * time.Millisecond)
	if s := tn.Status(); s.Silent >= 0 {
		t.Fatal("the ping got no answer", s)
	}
}
