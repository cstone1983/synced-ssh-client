// Command testhome plays the user's home network in tests: the far end of
// the VPN, with one machine behind it at 192.0.2.1 whose ports lead to ports
// on the computer it runs on. Not part of the app.
//
//	testhome -udp 51820 -control 127.0.0.1:9200 -map 22=127.0.0.1:2222
//
// GET /info gives its public key and port, POST /peer adds a device
// ({"public_key": ..., "address": "192.0.2.10"}), POST /peer with
// "remove": true removes it, and GET /peers reports traffic per device.
package main

import (
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"flag"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"sync"

	"golang.org/x/crypto/curve25519"
	"golang.org/x/net/dns/dnsmessage"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

const home = "192.0.2.1"

func hexOf(b64 string) (string, error) {
	b, err := base64.StdEncoding.DecodeString(b64)
	return hex.EncodeToString(b), err
}

func main() {
	udp := flag.Int("udp", 51820, "WireGuard port")
	control := flag.String("control", "127.0.0.1:9200", "control address")
	ports := flag.String("map", "", "port=address pairs, with commas")
	// A fixed key: whoever runs the tests may know it.
	secret := flag.String("seed", "sshsync-test-home-key-not-secret", "32 characters")
	flag.Parse()

	private := []byte(*secret)[:32]
	public, err := curve25519.X25519(private, curve25519.Basepoint)
	if err != nil {
		log.Fatal(err)
	}
	tun, stack, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr(home)}, nil, 1420)
	if err != nil {
		log.Fatal(err)
	}
	dev := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelError, ""))
	if err := dev.IpcSet("private_key=" + hex.EncodeToString(private) + "\nlisten_port=" + strconv.Itoa(*udp) + "\n"); err != nil {
		log.Fatal(err)
	}
	if err := dev.Up(); err != nil {
		log.Fatal(err)
	}
	for _, m := range strings.Split(*ports, ",") {
		from, to, ok := strings.Cut(m, "=")
		port, err := strconv.Atoi(from)
		if !ok || err != nil {
			log.Fatal("bad -map ", m)
		}
		l, err := stack.ListenTCP(&net.TCPAddr{Port: port})
		if err != nil {
			log.Fatal(err)
		}
		go forward(l, to)
	}
	go names(stack)

	var mu sync.Mutex
	http.HandleFunc("GET /info", func(w http.ResponseWriter, r *http.Request) {
		json.NewEncoder(w).Encode(map[string]any{
			"public_key": base64.StdEncoding.EncodeToString(public), "port": *udp, "address": home})
	})
	http.HandleFunc("GET /peers", func(w http.ResponseWriter, r *http.Request) {
		report, _ := dev.IpcGet()
		out, key := map[string]map[string]string{}, ""
		for _, line := range strings.Split(report, "\n") {
			k, v, _ := strings.Cut(line, "=")
			if k == "public_key" {
				b, _ := hex.DecodeString(v)
				key = base64.StdEncoding.EncodeToString(b)
				out[key] = map[string]string{}
			} else if key != "" && (strings.HasSuffix(k, "_bytes") || k == "last_handshake_time_sec") {
				out[key][k] = v
			}
		}
		json.NewEncoder(w).Encode(out)
	})
	http.HandleFunc("POST /peer", func(w http.ResponseWriter, r *http.Request) {
		var p struct {
			PublicKey string `json:"public_key"`
			Address   string `json:"address"`
			Remove    bool   `json:"remove"`
		}
		err := json.NewDecoder(r.Body).Decode(&p)
		key, kerr := hexOf(p.PublicKey)
		if err != nil || kerr != nil || len(key) != 64 {
			http.Error(w, "bad peer", 400)
			return
		}
		conf := "public_key=" + key + "\n"
		if p.Remove {
			conf += "remove=true\n"
		} else {
			conf += "replace_allowed_ips=true\nallowed_ip=" + p.Address + "/32\n"
		}
		mu.Lock()
		defer mu.Unlock()
		if err := dev.IpcSet(conf); err != nil {
			http.Error(w, err.Error(), 400)
			return
		}
		w.Write([]byte("{}"))
	})
	log.Print("home is up")
	log.Fatal(http.ListenAndServe(*control, nil))
}

func forward(l net.Listener, to string) {
	for {
		c, err := l.Accept()
		if err != nil {
			return
		}
		go func() {
			defer c.Close()
			far, err := net.Dial("tcp", to)
			if err != nil {
				return
			}
			defer far.Close()
			// Only this direction ends: the answer may still be on its way.
			go func() { io.Copy(far, c); far.(*net.TCPConn).CloseWrite() }()
			io.Copy(c, far)
		}()
	}
}

// names knows box.home.test and nothing else.
func names(stack *netstack.Net) {
	s, err := stack.ListenUDP(&net.UDPAddr{Port: 53})
	if err != nil {
		log.Fatal(err)
	}
	b := make([]byte, 1500)
	for {
		n, from, err := s.ReadFrom(b)
		if err != nil {
			return
		}
		var m dnsmessage.Message
		if m.Unpack(b[:n]) != nil || len(m.Questions) == 0 {
			continue
		}
		m.Response, m.RecursionAvailable, m.Additionals = true, true, nil
		q := m.Questions[0]
		if !strings.EqualFold(q.Name.String(), "box.home.test.") {
			m.RCode = dnsmessage.RCodeNameError
		} else if q.Type == dnsmessage.TypeA {
			m.Answers = []dnsmessage.Resource{{
				Header: dnsmessage.ResourceHeader{Name: q.Name, Type: q.Type, Class: q.Class, TTL: 60},
				Body:   &dnsmessage.AResource{A: netip.MustParseAddr(home).As4()}}}
		}
		out, _ := m.Pack()
		s.WriteTo(out, from)
	}
}
