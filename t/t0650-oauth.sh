#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='sib oauth CLI and credentials from the shell helper'
. "$(dirname "$0")/test-lib.sh"

(cd "$SOURCE_DIR/oauth" && go build -buildvcs=false -o "$RUNTIME/sib-oauth" .) || fail 'builds'
sib init >/dev/null 2>&1
export CLAUDE_CODE_VERSION=1.2.3
assert_eq 'usage: sib oauth <claude|codex> [login [--headless]|header]' "$(sib oauth --help)" 'shows usage'
expect_fail 'requires login' sib oauth claude
expect_fail 'checks returned state' sib oauth claude login --headless <<<'code#wrong'
expect_fail 'checks Codex state' sib oauth codex login --headless \
    <<<'http://localhost:1455/auth/callback?code=code&state=wrong'
expect_fail 'rejects unknown actions' sib oauth codex logout

# Use the existing file format without contacting a token endpoint.
mkdir -p "$SIB_DIR/auth"
printf '%s\n' '{"access":"first","refresh":"keep","expires":4102444800}' >"$SIB_DIR/auth/claude.json"
headers='Authorization: Bearer first
anthropic-beta: claude-code-20250219,oauth-2025-04-20
user-agent: claude-cli/1.2.3
x-app: cli'
assert_eq "$headers" "$(sib oauth claude)" 'prints all Claude request headers'
expect_fail 'Claude login does not sign in to Codex' sib oauth codex
printf '%s\n' '{"access":"second","refresh":"keep","expires":4102444800,"account":"acct-1"}' >"$SIB_DIR/auth/codex.json"
codex='Authorization: Bearer second
chatgpt-account-id: acct-1
originator: sib
OpenAI-Beta: responses=experimental
Accept: text/event-stream'
assert_eq "$codex" "$(sib oauth codex)" 'prints Codex headers from existing credentials'
assert_eq "$codex" "$(sib oauth codex header)" 'accepts explicit header action'
assert_eq "$headers" "$(sib oauth claude)" 'keeps Claude credentials separate'

test_done
