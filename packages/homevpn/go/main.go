package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"encoding/json"
	"sync"
	"unsafe"
)

var (
	mu      sync.Mutex
	tunnels = map[int64]*Tunnel{}
	nextID  int64
)

func answer(v any) *C.char {
	b, _ := json.Marshal(v)
	return C.CString(string(b))
}

func failed(err error) *C.char { return answer(map[string]string{"error": err.Error()}) }

func find(id int64) *Tunnel {
	mu.Lock()
	defer mu.Unlock()
	return tunnels[id]
}

// Every function that returns text returns JSON that the caller frees with
// homevpn_free. Problems come back as {"error": "..."}.

//export homevpn_start
func homevpn_start(config *C.char) *C.char {
	var c Config
	if err := json.Unmarshal([]byte(C.GoString(config)), &c); err != nil {
		return answer(map[string]string{"error": "bad settings"})
	}
	t, err := Start(c)
	if err != nil {
		return failed(err)
	}
	mu.Lock()
	nextID++
	id := nextID
	tunnels[id] = t
	mu.Unlock()
	return answer(map[string]any{"id": id, "port": t.Port, "token": t.Token})
}

//export homevpn_status
func homevpn_status(id C.longlong) *C.char {
	t := find(int64(id))
	if t == nil {
		return answer(map[string]string{"error": failClosed})
	}
	return answer(t.Status())
}

//export homevpn_result
func homevpn_result(id C.longlong, ticket *C.char) *C.char {
	t := find(int64(id))
	if t == nil {
		return answer(map[string]string{"error": failClosed})
	}
	known, why := t.Result(C.GoString(ticket))
	if known && why != "" {
		return answer(map[string]string{"error": why})
	}
	return answer(map[string]bool{"open": known})
}

//export homevpn_endpoint
func homevpn_endpoint(id C.longlong, endpoint *C.char) *C.char {
	t := find(int64(id))
	if t == nil {
		return answer(map[string]string{"error": failClosed})
	}
	if err := t.SetEndpoint(C.GoString(endpoint)); err != nil {
		return failed(err)
	}
	return answer(map[string]bool{"ok": true})
}

//export homevpn_shared
func homevpn_shared(id C.longlong, shared C.int, keepalive C.int) {
	if t := find(int64(id)); t != nil {
		t.SetShared(shared != 0, int(keepalive))
	}
}

//export homevpn_stop
func homevpn_stop(id C.longlong) {
	mu.Lock()
	t := tunnels[int64(id)]
	delete(tunnels, int64(id))
	mu.Unlock()
	if t != nil {
		t.Close()
	}
}

//export homevpn_keys
func homevpn_keys(private *C.char) *C.char {
	priv, pub, err := Keys(C.GoString(private))
	if err != nil {
		return failed(err)
	}
	return answer(map[string]string{"private_key": priv, "public_key": pub})
}

//export homevpn_free
func homevpn_free(p *C.char) { C.free(unsafe.Pointer(p)) }

func main() {}
