// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"io"
	"net/url"
	"strings"
	"testing"
)

func TestParseCode(t *testing.T) {
	for _, tc := range []struct{ redirect, input, want string }{
		{claudeCopy, "code", "code"}, {claudeCopy, "code#right", "code"}, {claudeCopy, "code#wrong", ""},
		{codexRedirect, codexRedirect + "?code=a%2Bb&state=right", "a+b"},
		{codexRedirect, codexRedirect + "?code=x&state=wrong", ""},
		{codexRedirect, codexRedirect + "?code=x", ""},
		{codexRedirect, codexRedirect + "?code=x&state=right&state=wrong", ""},
		{codexRedirect, "http://other/?code=x&state=right", ""},
	} {
		got, err := parseCode(tc.input, tc.redirect, "right")
		if got != tc.want || (err != nil) != (tc.want == "") {
			t.Errorf("%s: got %q, %v", tc.input, got, err)
		}
	}
}

func TestPastedLogin(t *testing.T) {
	for _, name := range []string{"codex", "claude"} {
		t.Run(name, func(t *testing.T) {
			p, err := lookup(name, t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			in, answer := io.Pipe()
			defer answer.Close()
			prompt, out := io.Pipe()
			defer prompt.Close()
			done := make(chan struct{})
			var grant map[string]string
			go func() {
				defer close(done)
				defer out.Close()
				defer in.Close()
				grant, err = p.login(context.Background(), in, out, true)
			}()
			var q url.Values
			s := bufio.NewScanner(prompt)
			for s.Scan() {
				if !strings.HasPrefix(s.Text(), p.authorizeURL+"?") {
					continue
				}
				u, e := url.Parse(s.Text())
				if e != nil {
					t.Fatal(e)
				}
				q = u.Query()
				go func() {
					if name == "codex" {
						fmt.Fprintln(answer, codexRedirect+"?code=a%2Bb&state="+q.Get("state"))
					} else {
						fmt.Fprintln(answer, "a+b#"+q.Get("state"))
					}
				}()
			}
			<-done
			if err != nil {
				t.Fatal(err)
			}
			sum := sha256.Sum256([]byte(grant["code_verifier"]))
			if grant["code"] != "a+b" || grant["redirect_uri"] != q.Get("redirect_uri") ||
				q.Get("state") == "" ||
				q.Get("state") == grant["code_verifier"] ||
				q.Get("code_challenge") != base64.RawURLEncoding.EncodeToString(sum[:]) {
				t.Fatal("grant does not match authorization request")
			}
			if (name == "claude") != (grant["state"] == q.Get("state")) {
				t.Fatal("unexpected grant state")
			}
		})
	}
}
