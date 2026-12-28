// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

// Sibwebd shows the output of sib log in a browser, and runs sib ask.
package main

import (
	"bytes"
	"cmp"
	"context"
	_ "embed"
	"encoding/json"
	"flag"
	"fmt"
	"html/template"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/yuin/goldmark"
	"github.com/yuin/goldmark/extension"
	"github.com/yuin/goldmark/parser"
	"github.com/yuin/goldmark/renderer/html"
	"github.com/yuin/goldmark/util"
)

//go:embed page.html
var pageHTML string

var page = template.Must(template.New("page").
	Funcs(template.FuncMap{"shortify": shortify}).Parse(pageHTML))

func shortify(s string) string {
	r := []rune(strings.Join(strings.Fields(s), " "))
	if len(r) > 20 {
		return string(r[:8]) + "..."
	}
	return string(r)
}

type node struct {
	Hash        string
	GraphParent string `json:"graph_parent"`
	Trace       map[string]string
}

func (n node) IsMessage() bool {
	return n.Trace["type"] == "" || n.Trace["type"] == "message"
}

// Body is the key to show as text.
func (n node) Body() string {
	// Reasoning may have only a summary. See Documentation/KeyFormat.rst
	if n.Trace["content"] == "" && n.Trace["summary"] != "" {
		return "summary"
	}
	return "content"
}

// Preview is the start of the body in one line.
func (n node) Preview() string {
	return oneLine(n.Trace[n.Body()], 200)
}

func oneLine(s string, n int) string {
	r := []rune(strings.Join(strings.Fields(s), " "))
	return string(r[:min(len(r), n)])
}

// Show raw HTML as text; goldmark drops it by default
var markdown = goldmark.New(
	goldmark.WithParser(parser.NewParser(
		parser.WithBlockParsers(
			without(parser.DefaultBlockParsers(), parser.NewHTMLBlockParser())...),
		parser.WithInlineParsers(
			without(parser.DefaultInlineParsers(), parser.NewRawHTMLParser())...),
		parser.WithParagraphTransformers(parser.DefaultParagraphTransformers()...),
	)),
	// Not all of GFM: its strikethrough takes the ~ of 1~2 and 3~4
	goldmark.WithExtensions(extension.Table, extension.Linkify),
	goldmark.WithRendererOptions(html.WithHardWraps()),
)

func without(list []util.PrioritizedValue, v any) []util.PrioritizedValue {
	return slices.DeleteFunc(list, func(p util.PrioritizedValue) bool { return p.Value == v })
}

func (n node) Markdown() template.HTML {
	if n.Trace["role"] != "assistant" && n.Trace["type"] != "reasoning" {
		return ""
	}
	var b strings.Builder
	markdown.Convert([]byte(n.Trace[n.Body()]), &b)
	return template.HTML(b.String())
}

func readLog(args ...string) (nodes []node, err error) {
	cmd := exec.Command("sib", append([]string{"log", "--json"}, args...)...)
	cmd.Stderr = os.Stderr
	out, err := cmd.Output()
	if err == nil {
		err = json.Unmarshal(out, &nodes)
	}
	return nodes, err
}

func history() []node {
	rows, _ := readLog("--reflog="+historyRef, "--ends", "--graph")
	// Each root is followed by its tips. Put the newest tree first.
	var list []node
	for end := len(rows); end > 0; {
		root := end - 1
		for root > 0 && rows[root].GraphParent != "" {
			root--
		}
		list = append(list, rows[root:end]...)
		end = root
	}
	return list
}

// firstQuestion gives the first text of the user in one line, or "".
func firstQuestion(nodes []node) string {
	for _, n := range nodes {
		if n.IsMessage() && n.Trace["role"] == "user" {
			if text := oneLine(n.Trace["content"], 72); text != "" {
				return text
			}
		}
	}
	return ""
}

type view struct {
	Nodes []node
	Job   *job
	Jobs  []*job // running or failed
	Past  []node
}

func (v view) Tip() string {
	if len(v.Nodes) == 0 {
		return ""
	}
	return v.Nodes[len(v.Nodes)-1].Hash
}

// Title is the first question, as later ones may be just "yes".
func (v view) Title() string {
	title := firstQuestion(v.Nodes)
	if title == "" && v.Job != nil {
		title = v.Job.Title
	}
	return cmp.Or(title, "sibwebd")
}

func show(w http.ResponseWriter, r *http.Request) {
	var v view
	// ?r= takes a <range>, which sib log takes; sib ask -p takes only a
	// <chain-ish>, and refuses the rest
	rng := r.URL.Query().Get("r")
	if id := r.URL.Query().Get("job"); id != "" {
		if v.Job = findJob(id); v.Job == nil {
			// Long finished, or of a server before this one
			http.Redirect(w, r, "/", http.StatusSeeOther)
			return
		}
		rng = v.Job.latest()
	}
	if rng != "" {
		var err error
		if v.Nodes, err = readLog(rng); err != nil {
			http.Error(w, "sib log failed", http.StatusInternalServerError)
			return
		}
	} else if v.Job == nil {
		v.Jobs = slices.DeleteFunc(listJobs(), func(j *job) bool {
			return !j.Running() && !j.Failed()
		})
		v.Past = history()
	}
	page.ExecuteTemplate(w, "page", v)
}

// sib runs a command that prints a chain.
func sib(input []byte, args ...string) (string, error) {
	cmd := exec.Command("sib", args...)
	cmd.Stdin = bytes.NewReader(input)
	cmd.Stderr = os.Stderr
	out, err := cmd.Output()
	return strings.TrimSpace(string(out)), err
}

// edit replaces the text of the trace ?h= in the chain ?r=, and answers with
// the chain that has the same traces after it. The old chain stays.
func edit(w http.ResponseWriter, r *http.Request) {
	text, err := io.ReadAll(r.Body)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	tip, hash := r.URL.Query().Get("r"), r.URL.Query().Get("h")
	nodes, err := readLog(tip)
	i := slices.IndexFunc(nodes, func(n node) bool { return n.Hash == hash })
	if err != nil || i < 0 {
		http.Error(w, "no such trace in the chain", http.StatusBadRequest)
		return
	}
	nodes[i].Trace[nodes[i].Body()] = string(text)
	trace, _ := json.Marshal(nodes[i].Trace)

	args := []string{"chain-jsonl"}
	if i > 0 {
		args = append(args, "-p", nodes[i-1].Hash)
	}
	chain, err := sib(trace, args...)
	if err == nil {
		chain, err = sib(nil, "pick-chain", "-p", chain, hash+".."+tip)
	}
	if err != nil {
		http.Error(w, "cannot edit the chain", http.StatusInternalServerError)
		return
	}
	io.WriteString(w, chain)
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

// Stop CSRF etc.
func guard(addr string, h http.Handler) http.Handler {
	listen, _, _ := net.SplitHostPort(addr)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// DNS rebinding
		u := url.URL{Host: r.Host}
		if name := u.Hostname(); net.ParseIP(name) == nil &&
			!strings.EqualFold(name, "localhost") && !strings.EqualFold(name, listen) {
			http.Error(w, "unknown host: "+r.Host, http.StatusForbidden)
			return
		}
		origin := r.Header.Get("Origin")
		if origin != "" && r.Method != "GET" && r.Method != "HEAD" {
			if o, err := url.Parse(origin); err != nil || !strings.EqualFold(o.Host, r.Host) {
				http.Error(w, "request from another site", http.StatusForbidden)
				return
			}
		}
		h.ServeHTTP(w, r)
	})
}

func main() {
	addr := flag.String("l", "127.0.0.1:8042", "listen on `address`")
	flag.Parse()

	http.HandleFunc("GET /{$}", show)
	// Answers with the id of the job
	http.HandleFunc("POST /{$}", func(w http.ResponseWriter, r *http.Request) {
		question, err := io.ReadAll(r.Body)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		io.WriteString(w, startJob(r.URL.Query().Get("r"), string(question)).ID)
	})
	http.HandleFunc("POST /edit", edit)
	http.HandleFunc("GET /job/{id}", follow)
	http.HandleFunc("POST /job/{id}/cancel", func(w http.ResponseWriter, r *http.Request) {
		j := findJob(r.PathValue("id"))
		if j == nil {
			http.NotFound(w, r)
			return
		}
		j.cancel()
	})

	// In groups of their own, the jobs do not get the Ctrl+C
	stop, _ := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	go func() {
		log.Fatal(http.ListenAndServe(*addr, guard(*addr, http.DefaultServeMux)))
	}()
	<-stop.Done()
	list := listJobs()
	for _, j := range list {
		j.cancel()
	}
	for _, j := range list {
		for j.Running() {
			time.Sleep(10 * time.Millisecond)
		}
	}
}
