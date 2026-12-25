// Package udp is WireGuard's UDP socket, made to last on Windows.
package udp

import (
	"errors"
	"runtime"
	"syscall"
	"time"

	"golang.zx2c4.com/wireguard/conn"
)

type bind struct{ conn.Bind }

// New is WireGuard's own socket for this system.
func New() conn.Bind {
	if runtime.GOOS == "windows" {
		return bind{conn.NewDefaultBind()}
	}
	return conn.NewDefaultBind()
}

// Open passes over what Windows reports on the next read when a packet that
// was sent met a closed port, for example at a router that is restarting.
// WireGuard takes such an error for the end of the socket, and the tunnel
// would stay deaf from then on. A closed socket is another error.
func (b bind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
	fns, port, err := b.Bind.Open(port)
	for i, fn := range fns {
		fns[i] = func(packets [][]byte, sizes []int, eps []conn.Endpoint) (int, error) {
			for bad := 0; ; bad++ {
				n, err := fn(packets, sizes, eps)
				var no syscall.Errno
				if !errors.As(err, &no) {
					return n, err
				}
				if bad >= 10 {
					time.Sleep(100 * time.Millisecond)
				}
			}
		}
	}
	return fns, port, err
}
