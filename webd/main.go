// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

// Sibwebd shows the output of sib log in a browser.
package main

import (
	_ "embed"
	"encoding/json"
	"flag"
	"html/template"
	"log"
	"net/http"
	"os"
	"os/exec"
	"slices"
	"strings"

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

// Body is the key to show as text.
func (n node) Body() string {
	// Reasoning may have only a summary. See Documentation/KeyFormat.rst
	if n.Trace["content"] == "" && n.Trace["summary"] != "" {
		return "summary"
	}
	return "content"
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

// part is a message, or the steps between two messages.
type part struct {
	Message *node
	Steps   []node
}

func split(nodes []node) (parts []part) {
	var steps []node
	flush := func() {
		if steps != nil {
			parts = append(parts, part{Steps: steps})
			steps = nil
		}
	}
	for _, n := range nodes {
		if t := n.Trace["type"]; t == "" || t == "message" {
			flush()
			parts = append(parts, part{Message: &n})
		} else {
			steps = append(steps, n)
		}
	}
	flush()
	return parts
}

func main() {
	addr := flag.String("l", "127.0.0.1:8042", "listen on `address`")
	flag.Parse()

	http.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		page.ExecuteTemplate(w, "index", nil)
	})
	http.HandleFunc("GET /c/{range...}", func(w http.ResponseWriter, r *http.Request) {
		cmd := exec.Command("sib", "log", "--json", r.PathValue("range"))
		cmd.Stderr = os.Stderr
		out, err := cmd.Output()
		if err != nil {
			http.Error(w, "sib log failed", http.StatusInternalServerError)
			return
		}
		var nodes []node
		json.Unmarshal(out, &nodes)
		page.ExecuteTemplate(w, "chain", split(nodes))
	})
	log.Fatal(http.ListenAndServe(*addr, nil))
}
