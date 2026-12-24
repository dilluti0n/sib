// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bufio"
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"math/rand/v2"
	"net/http"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"
)

type event struct {
	name string // "chain", "failed", or "" for the display
	data string
}

// job is a running sib ask.
type job struct {
	ID, Parent, Question, Title string

	cancel context.CancelFunc

	mu      sync.Mutex
	events  []event // from the last chain on, which has all before it
	dropped int     // the number of events before those
	rest    []byte  // the start of a character cut by the last Write
	done    bool
	wake    chan struct{} // closed and replaced on change
}

func (j *job) update(f func()) {
	j.mu.Lock()
	defer j.mu.Unlock()
	f()
	close(j.wake)
	j.wake = make(chan struct{})
}

func (j *job) add(name, data string) {
	j.update(func() {
		if name == "chain" {
			j.dropped += len(j.events)
			j.events = nil
		}
		j.events = append(j.events, event{name, data})
	})
}

// Write adds to the display. An event is text, so it ends at a character.
func (j *job) Write(p []byte) (int, error) {
	j.update(func() {
		b := append(j.rest, p...)
		n := len(b)
		for i := n - 1; i >= 0 && i >= n-utf8.UTFMax; i-- {
			if utf8.RuneStart(b[i]) {
				if !utf8.FullRune(b[i:]) {
					n = i
				}
				break
			}
		}
		j.rest = slices.Clone(b[n:])
		if n > 0 {
			j.events = append(j.events, event{"", string(b[:n])})
		}
	})
	return len(p), nil
}

func (j *job) Running() bool {
	j.mu.Lock()
	defer j.mu.Unlock()
	return !j.done
}

// latest gives the last chain of the job, or the one it was asked on.
func (j *job) latest() string {
	j.mu.Lock()
	defer j.mu.Unlock()
	if len(j.events) > 0 && j.events[0].name == "chain" {
		return j.events[0].data
	}
	return j.Parent
}

func (j *job) Failed() bool {
	j.mu.Lock()
	defer j.mu.Unlock()
	return len(j.events) > 0 && j.events[len(j.events)-1].name == "failed"
}

// historyRef has the last chain of each job in its reflog, with the title
// of its page. That outlives the server, and keeps the chains from git gc.
const historyRef = "refs/webd/HEAD"

func (j *job) record() {
	chain := j.latest()
	if chain == j.Parent {
		return
	}
	nodes, _ := readLog(chain)
	title := view{Nodes: nodes}.Title()
	cmd := exec.Command("sib", "update-ref", "-m", title, historyRef, chain)
	cmd.Stderr = os.Stderr
	// Ctrl+C stops the job, but not this
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Run()
}

type past struct {
	Hash, Title string
}

// history gives the jobs that are done, newest first, but not those that
// another one went on from.
func history() []past {
	// Fails if there is none yet
	out, _ := exec.Command("sib", "git", "log", "-g", "-n", "500",
		"--format=%H %gs", historyRef, "--").Output()
	var list []past
	args := []string{"git", "merge-base", "--independent"}
	for _, line := range strings.Split(strings.TrimSuffix(string(out), "\n"), "\n") {
		if hash, title, ok := strings.Cut(line, " "); ok {
			list = append(list, past{hash, title})
			args = append(args, hash)
		}
	}
	out, err := exec.Command("sib", args...).Output()
	tips := strings.Fields(string(out))
	list = slices.DeleteFunc(list, func(p past) bool {
		return err == nil && !slices.Contains(tips, p.Hash)
	})
	return list[:min(len(list), 50)]
}

var (
	jobsMu sync.Mutex
	jobs   []*job
)

func findJob(id string) *job {
	jobsMu.Lock()
	defer jobsMu.Unlock()
	if i := slices.IndexFunc(jobs, func(j *job) bool { return j.ID == id }); i >= 0 {
		return jobs[i]
	}
	return nil
}

// Newest first
func listJobs() []*job {
	jobsMu.Lock()
	defer jobsMu.Unlock()
	list := slices.Clone(jobs)
	slices.Reverse(list)
	return list
}

func startJob(parent, question string) *job {
	title := question
	if question == "" {
		out, _ := exec.Command("sib", "show", parent+":content").Output()
		title = string(out)
	}
	ctx, cancel := context.WithCancel(context.Background())
	j := &job{
		// Unique across restarts
		ID:     fmt.Sprintf("%d-%04x", time.Now().Unix(), rand.N(1<<16)),
		Parent: parent, Question: question, Title: cmp.Or(oneLine(title, 72), "(no text)"),
		cancel: cancel, wake: make(chan struct{}),
	}
	jobsMu.Lock()
	jobs = append(jobs, j)
	jobsMu.Unlock()

	go func() {
		defer cancel()
		if msg := j.run(ctx); msg != "" && ctx.Err() == nil {
			j.add("failed", msg)
		}
		j.record()
		j.update(func() { j.done = true })
		// For a browser that comes back soon
		time.AfterFunc(10*time.Minute, func() {
			jobsMu.Lock()
			defer jobsMu.Unlock()
			jobs = slices.DeleteFunc(jobs, func(k *job) bool { return k == j })
		})
	}()
	return j
}

// Returns the errors of sib ask
func (j *job) run(ctx context.Context) string {
	ids, idw, err := os.Pipe()
	if err != nil {
		return err.Error()
	}
	defer ids.Close()

	args := []string{"ask", "-K", "-i", "3"}
	if j.Parent == "" {
		args = append(args, "-n")
	} else if args = append(args, "-p", j.Parent); j.Question == "" {
		// Resend
		args = append(args, "-r")
	}
	var stderr bytes.Buffer
	cmd := exec.CommandContext(ctx, "sib", args...)
	cmd.Stdin = strings.NewReader(j.Question)
	cmd.Stdout = j
	cmd.Stderr = &stderr
	cmd.ExtraFiles = []*os.File{idw}
	// To kill curl and tools too
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM) }
	// A process a tool left behind may hold a pipe open
	cmd.WaitDelay = time.Second

	err = cmd.Start()
	idw.Close()
	if err != nil {
		return err.Error()
	}

	read := make(chan struct{})
	go func() {
		defer close(read)
		for sc := bufio.NewScanner(ids); sc.Scan(); {
			j.add("chain", sc.Text())
		}
	}()

	cmd.Wait()
	if ctx.Err() != nil {
		// Whatever ignored SIGTERM
		syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
	}
	// WaitDelay does not cover this pipe
	ids.SetReadDeadline(time.Now().Add(100 * time.Millisecond))
	<-read
	return stderr.String()
}

// A browser may drop a connection that is silent for some seconds, as
// Firefox does after any change of the network, even of a container.
const pingInterval = 2 * time.Second

// follow sends the events of a job as server-sent events, each with JSON
// as its data, and then "done". The id of an event is the number of events
// up to it, for a browser that connects again to go on from there.
func follow(w http.ResponseWriter, r *http.Request) {
	j := findJob(r.PathValue("id"))
	if j == nil {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	pos, _ := strconv.Atoi(r.Header.Get("Last-Event-ID"))
	ping := time.NewTicker(pingInterval)
	defer ping.Stop()
	for {
		j.mu.Lock()
		pos = max(j.dropped, min(pos, j.dropped+len(j.events)))
		events, done, wake := j.events[pos-j.dropped:], j.done, j.wake
		j.mu.Unlock()

		var b bytes.Buffer
		for i := 0; i < len(events); {
			e := events[i]
			i++
			// Send what is there of the display at once
			if e.name == "" {
				var text strings.Builder
				text.WriteString(e.data)
				for ; i < len(events) && events[i].name == ""; i++ {
					text.WriteString(events[i].data)
				}
				e.data = text.String()
			}
			writeEvent(&b, pos+i, e)
		}
		pos += len(events)
		if done {
			writeEvent(&b, pos, event{name: "done"})
		}
		if _, err := w.Write(b.Bytes()); err != nil {
			return
		}
		w.(http.Flusher).Flush()
		if done {
			return
		}

		select {
		case <-wake:
		case <-ping.C:
			if _, err := io.WriteString(w, ": ping\n\n"); err != nil {
				return
			}
		case <-r.Context().Done():
			return
		}
	}
}

func writeEvent(w io.Writer, id int, e event) {
	if e.name != "" {
		fmt.Fprintf(w, "event: %s\n", e.name)
	}
	// In JSON a line end in the data does not end the line
	data, _ := json.Marshal(e.data)
	fmt.Fprintf(w, "id: %d\ndata: %s\n\n", id, data)
}
