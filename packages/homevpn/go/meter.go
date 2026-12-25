package main

import (
	"encoding/binary"
	"errors"
	"runtime"
	"sync"
	"syscall"
	"time"

	"golang.zx2c4.com/wireguard/conn"
)

// meter sits between WireGuard and its UDP socket and notes since when
// something this end sent has gone unanswered. WireGuard's own counters only
// say that, not when.
//
// Packets for another device with the same key can arrive here too: the
// other end sends them wherever that key spoke from last. They carry the
// number of a session this end never opened, and don't count as an answer.
type meter struct {
	conn.Bind
	mu       sync.Mutex
	sessions [16]uint32 // numbers this end gave its latest sessions
	next     int
	waiting  time.Time
	heard    bool
}

// WireGuard's packets: the first byte is the kind, then the numbers.
const (
	kindInitiation = 1
	kindResponse   = 2
	kindData       = 4
	keepaliveSize  = 32 // a data packet with nothing in it, which gets no answer
)

func (m *meter) Send(bufs [][]byte, ep conn.Endpoint) error {
	m.mu.Lock()
	for _, b := range bufs {
		switch {
		case len(b) < 8:
		case b[0] == kindInitiation || b[0] == kindResponse:
			m.sessions[m.next%len(m.sessions)] = binary.LittleEndian.Uint32(b[4:])
			m.next++
			if b[0] == kindInitiation && m.waiting.IsZero() {
				m.waiting = time.Now()
			}
		case b[0] == kindData && len(b) > keepaliveSize && m.waiting.IsZero():
			m.waiting = time.Now()
		}
	}
	m.mu.Unlock()
	return m.Bind.Send(bufs, ep)
}

func (m *meter) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
	fns, port, err := m.Bind.Open(port)
	for i, fn := range fns {
		fns[i] = func(packets [][]byte, sizes []int, eps []conn.Endpoint) (int, error) {
			n, err := fn(packets, sizes, eps)
			for bad := 0; isRefusal(err); bad++ {
				if bad >= 10 {
					time.Sleep(100 * time.Millisecond)
				}
				n, err = fn(packets, sizes, eps)
			}
			for i := 0; i < n && err == nil; i++ {
				m.received(packets[i][:sizes[i]])
			}
			return n, err
		}
	}
	return fns, port, err
}

// isRefusal is true for what Windows reports on the next read when a packet
// that was sent met a closed door, for example a router that is restarting.
// WireGuard takes such an error for the end of the socket, and the tunnel
// would stay deaf from then on. A closed socket is another error.
func isRefusal(err error) bool {
	var no syscall.Errno
	return runtime.GOOS == "windows" && errors.As(err, &no)
}

func (m *meter) received(b []byte) {
	var session uint32
	switch {
	case len(b) >= 12 && b[0] == kindResponse:
		session = binary.LittleEndian.Uint32(b[8:])
	case len(b) >= keepaliveSize && b[0] == kindData:
		session = binary.LittleEndian.Uint32(b[4:])
	default:
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	for i := 0; i < min(m.next, len(m.sessions)); i++ {
		if m.sessions[i] == session {
			m.waiting, m.heard = time.Time{}, true
			return
		}
	}
}

// silentFor is zero when nothing is waiting for an answer.
func (m *meter) silentFor() time.Duration {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.waiting.IsZero() {
		return 0
	}
	return max(1, time.Since(m.waiting))
}

// hasHeard: the other end has answered at least once.
func (m *meter) hasHeard() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.heard
}

func (m *meter) restart() {
	m.mu.Lock()
	m.waiting = time.Now()
	m.mu.Unlock()
}
