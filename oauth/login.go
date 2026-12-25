// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net/url"
	"strings"
)

const (
	claudeCopy    = "https://platform.claude.com/oauth/code/callback"
	codexRedirect = "http://localhost:1455/auth/callback"
)

func nonce() (string, error) {
	var b [32]byte
	_, err := rand.Read(b[:])
	return base64.RawURLEncoding.EncodeToString(b[:]), err
}

func (p provider) authorize(redirect, state, verifier string) string {
	sum := sha256.Sum256([]byte(verifier))
	params := url.Values{
		"client_id": {p.clientID}, "response_type": {"code"},
		"scope": {p.scope}, "redirect_uri": {redirect}, "state": {state},
		"code_challenge":        {base64.RawURLEncoding.EncodeToString(sum[:])},
		"code_challenge_method": {"S256"},
	}
	if p.name == "claude" {
		params.Set("code", "true")
	} else {
		params.Set("id_token_add_organizations", "true")
		params.Set("codex_cli_simplified_flow", "true")
		params.Set("originator", "sib")
	}
	return p.authorizeURL + "?" + params.Encode()
}

// Do not report the input or a URL parsing error: both may contain a code.
func parseCode(input, redirect, state string) (string, error) {
	var code, returned string
	if redirect == claudeCopy {
		var ok bool
		code, returned, ok = strings.Cut(input, "#")
		if !ok {
			returned = state
		} // Claude's copy page can return just the code.
	} else {
		query, ok := strings.CutPrefix(input, redirect+"?")
		if !ok {
			return "", errors.New("unexpected redirect URL")
		}
		q, err := url.ParseQuery(query)
		if err != nil || len(q["state"]) != 1 || len(q["code"]) > 1 {
			return "", errors.New("invalid OAuth callback")
		}
		code, returned = q.Get("code"), q.Get("state")
	}
	if returned != state {
		return "", errors.New("OAuth state mismatch; run login again")
	}
	if code == "" {
		return "", errors.New("no authorization code returned")
	}
	return code, nil
}

func (p provider) login(
	ctx context.Context,
	in io.Reader,
	out io.Writer,
) (map[string]string, error) {
	state, err := nonce()
	if err != nil {
		return nil, err
	}
	verifier, err := nonce()
	if err != nil {
		return nil, err
	}
	redirect := codexRedirect
	if p.name == "claude" {
		redirect = claudeCopy
	}
	fmt.Fprintln(out, "Open this URL and sign in:\n\n"+p.authorize(redirect, state, verifier))
	if redirect == claudeCopy {
		fmt.Fprintln(out, "Paste the code shown:")
	} else {
		fmt.Fprintln(out, "Your browser will fail to open localhost:1455. That is expected.")
		fmt.Fprintln(out, "Copy the whole address from the address bar and paste it here.")
	}
	scanner := bufio.NewScanner(in)
	if !scanner.Scan() {
		return nil, errors.New("no login input")
	}
	code, err := parseCode(strings.TrimSpace(scanner.Text()), redirect, state)
	if err != nil {
		return nil, err
	}
	grant := map[string]string{
		"grant_type":    "authorization_code",
		"code":          code,
		"redirect_uri":  redirect,
		"code_verifier": verifier,
	}
	if p.name == "claude" {
		grant["state"] = state
	}
	return grant, nil
}
