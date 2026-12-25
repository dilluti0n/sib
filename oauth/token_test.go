// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
)

func testProvider(t *testing.T, name string, handler http.HandlerFunc) provider {
	t.Helper()
	s := httptest.NewServer(handler)
	t.Cleanup(s.Close)
	return provider{
		name:     name,
		tokenURL: s.URL,
		clientID: "test",
		agent:    "sib",
		file:     filepath.Join(t.TempDir(), "auth", name+".json"),
	}
}

func TestConcurrentRefresh(t *testing.T) {
	var calls atomic.Int32
	p := testProvider(t, "claude", func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		var grant map[string]string
		if r.Header.Get("Content-Type") != "application/json" ||
			json.NewDecoder(r.Body).Decode(&grant) != nil ||
			grant["refresh_token"] != "old" ||
			grant["grant_type"] != "refresh_token" {
			t.Error("wrong refresh request")
		}
		fmt.Fprint(w, `{"access_token":"new","expires_in":3600}`)
	})
	if err := os.MkdirAll(filepath.Dir(p.file), 0700); err != nil {
		t.Fatal(err)
	}
	if err := p.save(token{Access: "expired", Refresh: "old"}); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	for range 4 {
		go func() {
			defer func() { done <- struct{}{} }()
			got, err := p.credentials(context.Background(), nil)
			if err != nil || got.Access != "new" || got.Refresh != "old" {
				t.Errorf("refresh failed: %v", err)
			}
		}()
	}
	for range 4 {
		<-done
	}
	if calls.Load() != 1 {
		t.Fatalf("%d refreshes", calls.Load())
	}
	info, err := os.Stat(p.file)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0600 {
		t.Fatal(info.Mode())
	}
}

func TestCodexExchange(t *testing.T) {
	payload := base64.RawURLEncoding.EncodeToString(
		[]byte(`{"https://api.openai.com/auth":{"chatgpt_account_id":"acct-1"}}`),
	)
	p := testProvider(t, "codex", func(w http.ResponseWriter, r *http.Request) {
		if r.FormValue("code") != "a+b" || r.FormValue("client_id") != "test" ||
			r.FormValue("state") != "" {
			t.Error("wrong authorization form")
		}
		fmt.Fprintf(w, `{"access_token":"a.%s.b","refresh_token":"new","expires_in":3600}`, payload)
	})
	got, err := p.credentials(
		context.Background(),
		map[string]string{"code": "a+b", "grant_type": "authorization_code"},
	)
	if err != nil || got.Account != "acct-1" || got.Refresh != "new" {
		t.Fatalf("exchange failed: %v", err)
	}
}

func TestBadResponseKeepsCredentials(t *testing.T) {
	p := testProvider(t, "codex", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `{"access_token":"broken","refresh_token":"new","expires_in":3600}`)
	})
	if err := os.MkdirAll(filepath.Dir(p.file), 0700); err != nil {
		t.Fatal(err)
	}
	if err := p.save(token{Access: "old", Refresh: "keep", Account: "acct"}); err != nil {
		t.Fatal(err)
	}
	before, _ := os.ReadFile(p.file)
	if _, err := p.credentials(context.Background(), nil); err == nil {
		t.Fatal("accepted bad token")
	}
	after, err := os.ReadFile(p.file)
	if err != nil || string(before) != string(after) {
		t.Fatal("lost credentials")
	}
}
