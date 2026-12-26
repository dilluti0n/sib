// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
)

const usage = "usage: sib oauth <claude|codex> [login [--headless]|header]"

func lookup(name, dir string) (provider, error) {
	p := provider{name: name, file: filepath.Join(dir, "auth", name+".json")}
	switch name {
	case "claude":
		// Anthropic does not support other applications using Claude Code's
		// client. See contrib/sib-claude for the backend and account caveat.
		p.clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
		p.authorizeURL = "https://claude.ai/oauth/authorize"
		p.tokenURL = "https://platform.claude.com/v1/oauth/token"
		p.scope = "org:create_api_key user:profile user:inference " +
			"user:sessions:claude_code user:mcp_servers user:file_upload"
		version := os.Getenv("CLAUDE_CODE_VERSION")
		if version == "" {
			version = "2.1.322"
		}
		p.agent = "claude-cli/" + version
	case "codex":
		p.clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
		p.authorizeURL = "https://auth.openai.com/oauth/authorize"
		p.tokenURL = "https://auth.openai.com/oauth/token"
		p.scope = "openid profile email offline_access"
		p.agent = "sib"
	default:
		return provider{}, errors.New(usage)
	}
	return p, nil
}

func (p provider) cmdHeader(ctx context.Context) error {
	t, err := p.credentials(ctx, nil)
	if err != nil {
		return err
	}
	var extra string
	if p.name == "codex" {
		extra = "chatgpt-account-id: " + t.Account + "\n" +
			"originator: sib\n" +
			"OpenAI-Beta: responses=experimental\n" +
			"Accept: text/event-stream"
	} else {
		extra = "anthropic-beta: claude-code-20250219,oauth-2025-04-20\n" +
			"user-agent: " + p.agent + "\n" +
			"x-app: cli"
	}
	_, err = fmt.Fprintf(os.Stdout, "Authorization: Bearer %s\n%s\n", t.Access, extra)
	return err
}

func (p provider) cmdLogin(ctx context.Context, headless bool) error {
	grant, err := p.login(ctx, os.Stdin, os.Stderr, headless)
	if err != nil {
		return err
	}
	if _, err := p.credentials(ctx, grant); err != nil {
		return err
	}
	fmt.Fprintln(os.Stderr, "Signed in; tokens saved to", p.file)
	return nil
}

func run(ctx context.Context, args []string) error {
	if len(args) == 0 {
		return errors.New(usage)
	}
	if last := args[len(args)-1]; last == "-h" || last == "--help" {
		fmt.Println(usage)
		return nil
	}
	dir := os.Getenv("SIB_DIR")
	if dir == "" {
		return errors.New("SIB_DIR is not set")
	}
	p, err := lookup(args[0], dir)
	if err != nil {
		return err
	}
	args = args[1:]
	switch {
	case len(args) == 0, slices.Equal(args, []string{"header"}):
		return p.cmdHeader(ctx)
	case slices.Equal(args, []string{"login"}):
		return p.cmdLogin(ctx, false)
	case slices.Equal(args, []string{"login", "--headless"}):
		return p.cmdLogin(ctx, true)
	default:
		return errors.New(usage)
	}
}

func main() {
	if err := run(context.Background(), os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "sib-oauth:", err)
		os.Exit(1)
	}
}
