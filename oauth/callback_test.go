// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"io"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"
)

func TestBrowserLogin(t *testing.T) {
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	redirect := "http://" + ln.Addr().String() + "/auth/callback"
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() {
		code, err := waitCode(ctx, ln, redirect, "random", strings.NewReader(""))
		if code != "a+b" {
			t.Errorf("unexpected code %q", code)
		}
		done <- err
	}()
	for _, tc := range []struct {
		suffix string
		status int
	}{
		{"/other?code=x&state=random", 404},
		{"?code=x&state=wrong", 400},
		{"?code=a%2Bb&state=random", 200},
	} {
		req, err := http.NewRequestWithContext(ctx, "GET", redirect+tc.suffix, nil)
		if err != nil {
			t.Fatal(err)
		}
		resp, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		body, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil || resp.StatusCode != tc.status || len(body) == 0 ||
			strings.Contains(string(body), "random") {
			t.Fatalf("unexpected callback response: %d %q", resp.StatusCode, body)
		}
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

func TestRemoteBrowser(t *testing.T) {
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	input := strings.NewReader(codexRedirect + "?state=random&code=test\n")
	code, err := waitCode(ctx, ln, codexRedirect, "random", input)
	if code != "test" || err != nil {
		t.Fatalf("pasted callback: %q %v", code, err)
	}
}
