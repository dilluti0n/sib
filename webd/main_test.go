// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestGuard(t *testing.T) {
	ok := http.HandlerFunc(func(http.ResponseWriter, *http.Request) {})
	for _, c := range []struct {
		listen, method, host, origin string
		want                         int
	}{
		{"127.0.0.1:8042", "POST", "127.0.0.1:8042", "http://127.0.0.1:8042", 200},
		{"127.0.0.1:8042", "POST", "localhost:8042", "http://localhost:8042", 200},
		{"[::1]:8042", "POST", "[::1]:8042", "http://[::1]:8042", 200},
		{":8042", "GET", "192.168.0.2:8042", "", 200},
		{"box.lan:8042", "POST", "box.lan:8042", "http://box.lan:8042", 200},
		{"127.0.0.1:8042", "POST", "127.0.0.1:8042", "", 200},
		{"127.0.0.1:8042", "GET", "127.0.0.1:8042", "http://evil.example", 200},

		{"127.0.0.1:8042", "POST", "127.0.0.1:8042", "http://evil.example", 403},
		{"127.0.0.1:8042", "POST", "127.0.0.1:8042", "http://127.0.0.1:3000", 403},
		{"127.0.0.1:8042", "POST", "127.0.0.1:8042", "null", 403},
		{"127.0.0.1:8042", "POST", "evil.example:8042", "http://evil.example:8042", 403},
		{"127.0.0.1:8042", "GET", "evil.example:8042", "", 403},
		{":8042", "GET", "evil.example:8042", "", 403},
	} {
		r := httptest.NewRequest(c.method, "/", nil)
		r.Host = c.host
		if c.origin != "" {
			r.Header.Set("Origin", c.origin)
		}
		w := httptest.NewRecorder()
		guard(c.listen, ok).ServeHTTP(w, r)
		if w.Code != c.want {
			t.Errorf("%+v: got %d", c, w.Code)
		}
	}
}
