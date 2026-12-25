// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// Codex registers one fixed redirect. Claude accepts a dynamic port.
func (p provider) listen() (net.Listener, string, error) {
	if p.name == "codex" {
		ln, err := net.Listen("tcp4", "127.0.0.1:1455")
		return ln, codexRedirect, err
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:53692")
	if err != nil {
		ln, err = net.Listen("tcp4", "127.0.0.1:0")
	}
	if err != nil {
		return nil, "", err
	}
	return ln, fmt.Sprintf("http://localhost:%d/callback", ln.Addr().(*net.TCPAddr).Port), nil
}

// Only the CLI calls this, once per process. On browser success the
// process exits without waiting for a blocked read from the terminal.
func waitCode(
	ctx context.Context,
	ln net.Listener,
	redirect, state string,
	in io.Reader,
) (string, error) {
	codes := make(chan string, 1)
	failed := make(chan error, 1)
	if ln != nil {
		u, err := url.Parse(redirect)
		if err != nil {
			return "", err
		}
		srv := &http.Server{ReadHeaderTimeout: 5 * time.Second, MaxHeaderBytes: 16384}
		srv.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Cache-Control", "no-store")
			w.Header().Set("Referrer-Policy", "no-referrer")
			if r.Method != "GET" || r.Host != u.Host || r.URL.Path != u.Path {
				http.NotFound(w, r)
				return
			}
			code, err := parseCode(redirect+"?"+r.URL.RawQuery, redirect, state)
			if errors.Is(err, errDenied) {
				http.Error(w, "Authorization failed. Return to the terminal.", http.StatusForbidden)
				select {
				case failed <- err:
				default:
				}
				return
			}
			if err != nil {
				http.Error(
					w,
					"Invalid login callback. Return to the terminal.",
					http.StatusBadRequest,
				)
				return
			}
			fmt.Fprintln(w, "Authorization received. Return to the terminal to check sign-in.")
			select {
			case codes <- code:
			default:
			}
		})
		go func() {
			if err := srv.Serve(ln); !errors.Is(err, http.ErrServerClosed) {
				failed <- err
			}
		}()
		defer func() {
			// Let the handler finish writing the browser response.
			stop, cancel := context.WithTimeout(context.Background(), time.Second)
			defer cancel()
			if srv.Shutdown(stop) != nil {
				srv.Close()
			}
		}()
	}
	go func() {
		s := bufio.NewScanner(in)
		if !s.Scan() {
			// A browser can still complete login with stdin closed.
			if ln == nil {
				failed <- errors.New("no login input")
			}
			return
		}
		code, err := parseCode(strings.TrimSpace(s.Text()), redirect, state)
		if err != nil {
			failed <- err
			return
		}
		codes <- code
	}()
	select {
	case <-ctx.Done():
		return "", ctx.Err()
	case err := <-failed:
		return "", err
	case code := <-codes:
		return code, nil
	}
}
