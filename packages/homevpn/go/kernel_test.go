package main

import (
	"fmt"
	"net"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
)

// Against the Linux kernel's own WireGuard. Needs root; run by CI.
func TestKernel(t *testing.T) {
	if os.Getenv("HOMEVPN_KERNEL") == "" {
		t.Skip("set HOMEVPN_KERNEL=1 and run as root")
	}
	sh := func(script, in string) string {
		c := exec.Command("sh", "-ec", script)
		c.Stdin = strings.NewReader(in)
		out, err := c.CombinedOutput()
		if err != nil {
			t.Fatal(script, ": ", string(out))
		}
		return strings.TrimSpace(string(out))
	}
	priv, pub := newKeys(t)
	psk, _ := newKeys(t)
	server := sh("wg genkey", "")
	serverPub := sh("wg pubkey", server)
	if _, ours, err := Keys(server); err != nil || ours != serverPub {
		t.Fatal("wg finds another public key", err)
	}
	sh("ip link del wgtest 2>/dev/null || true; ip link add wgtest type wireguard; "+
		"ip addr add 192.0.2.1/24 dev wgtest; ip link set wgtest up; wg setconf wgtest /dev/stdin",
		fmt.Sprintf("[Interface]\nPrivateKey=%s\nListenPort=51833\n[Peer]\nPublicKey=%s\nPresharedKey=%s\nAllowedIPs=192.0.2.10/32\n", server, pub, psk))
	defer exec.Command("ip", "link", "del", "wgtest").Run()

	l, err := net.Listen("tcp4", "192.0.2.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			go func() {
				b := make([]byte, 1000)
				for {
					n, err := c.Read(b)
					if err != nil {
						c.Close()
						return
					}
					c.Write(b[:n])
				}
			}()
		}
	}()
	tn := start(t, Config{PrivateKey: priv, PublicKey: serverPub, PresharedKey: psk, Endpoint: "127.0.0.1:51833",
		Addresses: []string{"192.0.2.10/32"}, Networks: []string{"192.0.2.0/24"}, Shared: true})
	c, why := ask(t, tn, tn.Token, l.Addr().String())
	if why != "" || !echoes(c, "through the kernel") {
		t.Fatal(why)
	}
	if _, why := ask(t, tn, tn.Token, "192.0.2.1:9"); why != failRefused {
		t.Fatal(why)
	}
	// It answers the ping that a shared tunnel relies on.
	tn.meter.restart()
	tn.askForLife()
	time.Sleep(500 * time.Millisecond)
	if s := tn.Status(); s.Silent >= 0 {
		t.Fatal("the ping got no answer", s)
	}
	if !echoes(c, "again") {
		t.Fatal("the connection is gone")
	}
	if d := sh("wg show wgtest latest-handshakes", ""); strings.HasSuffix(d, "\t0") {
		t.Fatal("no handshake:", d)
	}
}
