// Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
// SPDX-License-Identifier: GPL-3.0-only

package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

type provider struct {
	name, clientID, agent         string
	authorizeURL, tokenURL, scope string
	file                          string
}

// Keep the shell helper's file format. Expires already includes the
// five-minute refresh margin.
type token struct {
	Access  string `json:"access"`
	Refresh string `json:"refresh"`
	Expires int64  `json:"expires"`
	Account string `json:"account,omitempty"`
}

func (p provider) save(t token) error {
	f, err := os.CreateTemp(filepath.Dir(p.file), ".token-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	err = json.NewEncoder(f).Encode(t)
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), p.file)
}

// The account claim selects the workspace for requests, not whether the
// token is trusted. The server authenticates the bearer token.
func accountID(access string) string {
	parts := strings.Split(access, ".")
	if len(parts) != 3 {
		return ""
	}
	payload, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return ""
	}
	var claims struct {
		Auth struct {
			Account string `json:"chatgpt_account_id"`
		} `json:"https://api.openai.com/auth"`
	}
	if json.Unmarshal(payload, &claims) != nil {
		return ""
	}
	return claims.Auth.Account
}

var client = &http.Client{
	Timeout: 30 * time.Second,
	// Never forward a token request body to a redirect target.
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}

func (p provider) exchange(ctx context.Context, grant map[string]string) (token, error) {
	grant["client_id"] = p.clientID
	var body string
	var media string
	if p.name == "codex" {
		form := url.Values{}
		for k, v := range grant {
			form.Set(k, v)
		}
		body, media = form.Encode(), "application/x-www-form-urlencoded"
	} else {
		data, err := json.Marshal(grant)
		if err != nil {
			return token{}, err
		}
		body, media = string(data), "application/json"
	}
	req, err := http.NewRequestWithContext(
		ctx,
		http.MethodPost,
		p.tokenURL,
		strings.NewReader(body),
	)
	if err != nil {
		return token{}, err
	}
	req.Header.Set("Content-Type", media)
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", p.agent)
	resp, err := client.Do(req)
	if err != nil {
		return token{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return token{}, fmt.Errorf("token exchange: HTTP %d", resp.StatusCode)
	}
	var result struct {
		Access   string `json:"access_token"`
		Refresh  string `json:"refresh_token"`
		Lifetime int64  `json:"expires_in"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&result); err != nil {
		return token{}, errors.New("invalid token response")
	}
	t := token{
		Access:  result.Access,
		Refresh: result.Refresh,
		Expires: time.Now().Unix() + result.Lifetime - 300,
	}
	if t.Refresh == "" {
		t.Refresh = grant["refresh_token"]
	}
	if p.name == "codex" {
		t.Account = accountID(t.Access)
	}
	if !p.valid(t) || result.Lifetime <= 300 {
		return token{}, errors.New("invalid or expired token response")
	}
	return t, nil
}

func (p provider) valid(t token) bool {
	return t.Access != "" && t.Refresh != "" && (p.name != "codex" || t.Account != "") &&
		!strings.ContainsAny(t.Access+t.Account+p.agent, "\r\n")
}

// Serialize login and refresh, but never wait for browser input under
// the lock. A refresh token can only be used once by concurrent asks.
func (p provider) credentials(ctx context.Context, grant map[string]string) (token, error) {
	if err := os.MkdirAll(filepath.Dir(p.file), 0700); err != nil {
		return token{}, err
	}
	lock, err := os.OpenFile(p.file+".flock", os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return token{}, err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		return token{}, err
	}
	if grant == nil {
		data, err := os.ReadFile(p.file)
		if errors.Is(err, os.ErrNotExist) {
			return token{}, fmt.Errorf("not signed in; run sib oauth %s login", p.name)
		}
		if err != nil {
			return token{}, err
		}
		var t token
		if json.Unmarshal(data, &t) != nil || !p.valid(t) {
			return token{}, fmt.Errorf("invalid credentials in %s", p.file)
		}
		if t.Expires > time.Now().Unix() {
			return t, nil
		}
		grant = map[string]string{"grant_type": "refresh_token", "refresh_token": t.Refresh}
	}
	t, err := p.exchange(ctx, grant)
	if err != nil {
		return token{}, err
	}
	return t, p.save(t)
}
