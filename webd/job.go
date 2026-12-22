// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bufio"
	"bytes"
	"io"
	"net/http"
	"os"
	"os/exec"
	"time"
)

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
