// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"
	"time"
)

// follower serves a job with no process, to write to by hand.
func follower(t *testing.T) (*job, string) {
	j := &job{ID: t.Name(), wake: make(chan struct{})}
	jobsMu.Lock()
	jobs = append(jobs, j)
	jobsMu.Unlock()
	t.Cleanup(func() {
		jobsMu.Lock()
		defer jobsMu.Unlock()
		jobs = slices.DeleteFunc(jobs, func(k *job) bool { return k == j })
	})
	mux := http.NewServeMux()
	mux.HandleFunc("GET /job/{id}", follow)
	s := httptest.NewServer(mux)
	t.Cleanup(s.Close)
	return j, s.URL + "/job/"
}

func read(t *testing.T, r io.Reader, want string) {
	t.Helper()
	got := make([]byte, len(want))
	if _, err := io.ReadFull(r, got); err != nil || string(got) != want {
		t.Fatalf("read %q, %v, want %q", got, err, want)
	}
}

func get(t *testing.T, ctx context.Context, url string) *http.Response {
	t.Helper()
	req, _ := http.NewRequestWithContext(ctx, "GET", url, nil)
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { res.Body.Close() })
	return res
}

func TestFollow(t *testing.T) {
	j, url := follower(t)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Answers before there is any output
	first := get(t, ctx, url+j.ID)
	if got := first.Header.Get("Content-Type"); got != "text/event-stream" {
		t.Errorf("content type %q", got)
	}
	one := "id: 1\ndata: \"one\\n\"\n\n"
	io.WriteString(j, "one\n")
	read(t, first.Body, one)

	// Another reader gets it too, and may leave
	leave, left := context.WithCancel(ctx)
	read(t, get(t, leave, url+j.ID).Body, one)
	left()

	two := "event: chain\nid: 2\ndata: \"two\"\n\n"
	j.add("chain", "two")
	read(t, first.Body, two)
	j.update(func() { j.done = true })
	done := "event: done\nid: 2\ndata: \"\"\n\n"
	if rest, err := io.ReadAll(first.Body); err != nil || string(rest) != done {
		t.Errorf("read %q, %v at the end", rest, err)
	}
	if res := get(t, ctx, url+"none"); res.StatusCode != http.StatusNotFound {
		t.Errorf("status %d for no job", res.StatusCode)
	}

	for last, want := range map[string]string{
		"": two + done, "1": two + done, "2": done, "9": done, "-1": two + done, "x": two + done,
	} {
		if got := followFrom(t, url+j.ID, last); got != want {
			t.Errorf("after %q: read %q, want %q", last, got, want)
		}
	}
}

// followFrom reads a finished job as a browser that connects again.
func followFrom(t *testing.T, url, last string) string {
	t.Helper()
	req, _ := http.NewRequest("GET", url, nil)
	req.Header.Set("Last-Event-ID", last)
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	all, err := io.ReadAll(res.Body)
	if err != nil {
		t.Fatal(err)
	}
	return string(all)
}

func TestChainDropsWhatItHas(t *testing.T) {
	j, url := follower(t)
	j.Parent = "parent"
	io.WriteString(j, "one")
	if got := j.latest(); got != "parent" {
		t.Errorf("latest is %q with no chain yet", got)
	}
	j.add("chain", "old")
	j.add("chain", "tip")
	io.WriteString(j, "two")
	j.update(func() { j.done = true })
	if got := j.latest(); got != "tip" {
		t.Errorf("latest is %q", got)
	}
	if want := []event{{"chain", "tip"}, {"", "two"}}; !slices.Equal(j.events, want) {
		t.Errorf("keeps %q, want %q", j.events, want)
	}

	two := "id: 4\ndata: \"two\"\n\nevent: done\nid: 4\ndata: \"\"\n\n"
	all := "event: chain\nid: 3\ndata: \"tip\"\n\n" + two
	// Also a browser that has only a part of what is dropped
	for last, want := range map[string]string{"": all, "1": all, "2": all, "3": two} {
		if got := followFrom(t, url+j.ID, last); got != want {
			t.Errorf("after %q: read %q, want %q", last, got, want)
		}
	}
}

func TestFollowPings(t *testing.T) {
	j, url := follower(t)
	ctx, cancel := context.WithTimeout(context.Background(), 3*pingInterval)
	defer cancel()
	read(t, get(t, ctx, url+j.ID).Body, ": ping\n\n: ping\n\n")
	j.update(func() { j.done = true })
}

func TestWriteKeepsCharactersWhole(t *testing.T) {
	j := &job{wake: make(chan struct{})}
	for _, b := range []byte("a한🙂") {
		j.Write([]byte{b})
	}
	want := []event{{"", "a"}, {"", "한"}, {"", "🙂"}}
	if !slices.Equal(j.events, want) {
		t.Errorf("got %q, want %q", j.events, want)
	}
}
