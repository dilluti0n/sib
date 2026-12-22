// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

// Sibwebd shows the output of sib log in a browser, and runs sib ask.
package main

import (
	"bufio"
	"bytes"
	_ "embed"
	"encoding/json"
	"flag"
	"html/template"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"slices"
	"strings"
	"sync"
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
	Hash  string
	Trace map[string]string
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
	r := []rune(strings.Join(strings.Fields(n.Trace[n.Body()]), " "))
	return string(r[:min(len(r), 200)])
}

// Show raw HTML as text; goldmark drops it by default
var markdown = goldmark.New(
	goldmark.WithParser(parser.NewParser(
		parser.WithBlockParsers(without(parser.DefaultBlockParsers(), parser.NewHTMLBlockParser())...),
		parser.WithInlineParsers(without(parser.DefaultInlineParsers(), parser.NewRawHTMLParser())...),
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

// stream sends each write to the browser at once. Two goroutines write
// to it.
type stream struct {
	sync.Mutex
	w http.ResponseWriter
}

func (s *stream) Write(p []byte) (int, error) {
	s.Lock()
	defer s.Unlock()
	n, err := s.w.Write(p)
	s.w.(http.Flusher).Flush()
	return n, err
}

// ask streams what sib ask displays for the request body. A NUL starts a
// line with the id of each chain sib ask makes, "id <hash>", or "error"
// and the errors to the end. The display has no NUL, as sib escapes
// control characters.
func ask(w http.ResponseWriter, r *http.Request) {
	ids, idw, err := os.Pipe()
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	defer ids.Close()

	// The server cannot read the body once it has started to answer
	input, _ := io.ReadAll(r.Body)
	args := []string{"ask", "-K", "-i", "3"}
	if parent := r.URL.Query().Get("r"); parent == "" {
		args = append(args, "-n")
	} else if args = append(args, "-p", parent); len(input) == 0 {
		// Nobody means to send an empty message; send the chain as it
		// is, as after a failure
		args = append(args, "-r")
	}
	out := &stream{w: w}
	var stderr bytes.Buffer
	cmd := exec.Command("sib", args...)
	cmd.Stdin = bytes.NewReader(input)
	cmd.Stdout = out
	cmd.Stderr = &stderr
	cmd.ExtraFiles = []*os.File{idw}

	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	done := make(chan struct{})
	go func() {
		for sc := bufio.NewScanner(ids); sc.Scan(); {
			io.WriteString(out, "\x00id "+sc.Text()+"\n")
		}
		close(done)
	}()
	err = cmd.Start()
	idw.Close()
	if err == nil {
		cmd.Wait()
	}
	// A process a tool left behind may hold the pipe open; take what is
	// there and go
	ids.SetReadDeadline(time.Now().Add(100 * time.Millisecond))
	<-done
	if stderr.Len() > 0 {
		io.WriteString(out, "\x00error\n"+stderr.String())
	}
}

func main() {
	addr := flag.String("l", "127.0.0.1:8042", "listen on `address`")
	flag.Parse()

	// ?r= takes a <range>, which sib log takes; sib ask -p takes only a
	// <chain-ish>, and refuses the rest
	http.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		rng := r.URL.Query().Get("r")
		if rng == "" {
			page.ExecuteTemplate(w, "index", nil)
			return
		}
		cmd := exec.Command("sib", "log", "--json", rng)
		cmd.Stderr = os.Stderr
		out, err := cmd.Output()
		if err != nil {
			http.Error(w, "sib log failed", http.StatusInternalServerError)
			return
		}
		var nodes []node
		json.Unmarshal(out, &nodes)
		page.ExecuteTemplate(w, "chain", nodes)
	})
	http.HandleFunc("POST /{$}", ask)
	log.Fatal(http.ListenAndServe(*addr, nil))
}
