#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='Saved chain decorations and filtering'
. "$(dirname -- "$0")/test-lib.sh"

sib init >/dev/null 2>&1
assert_eq '[]' "$(sib log --json --refs-only)" 'empty store has no saved nodes'
root=$(sib chain-jsonl <<<'{"role":"user","content":"start"}')
mid=$(sib chain-jsonl -p "$root" <<<'{"role":"assistant","content":"hidden"}')
a=$(sib chain-jsonl -p "$mid" <<<'{"role":"user","content":"first"}')
b=$(sib chain-jsonl -p "$mid" <<<'{"role":"user","content":"second"}')
sib update-ref --no-deref HEAD "$mid"
sib update-ref refs/remotes/hub/shared "$mid"
assert_eq '' "$(sib log --refs-only)" 'detached HEAD and remote refs are not saved names'
sib save base "$root" 2>/dev/null
sib save topic/a "$a" 2>/dev/null
sib save topic/b "$b" 2>/dev/null
sib save -- -dash "$a" 2>/dev/null

assert_contains "$(sib log topic/a)" "chain $a (-dash, topic/a)" 'full log decorates aliases'
assert_contains "$(sib log --oneline)" '(HEAD, refs/remotes/hub/shared)' \
    'flat history marks detached HEAD and remote names'
assert_eq '["refs/remotes/hub/shared"]' "$(sib log --json --oneline "$root..$mid" | jq -c '.[0].names')" \
    'remote names are full ref names'
assert_eq "$mid" "$(sib rev-parse "$(sib log --json --oneline "$root..$mid" | jq -r '.[0].names[0]')")" \
    'every name in JSON is a chain-ish'
assert_eq '3 4' "$(sib log --refs-only --oneline | awk 'END { printf NR }') $(sib log --refs-only --remotes --oneline | awk 'END { print NR }')" \
    '--remotes counts remote names as saved'
assert_eq hidden "$(sib log --remotes --oneline | sed -n '$s/.*: //p')" \
    '--remotes alone walks remote conversations only'
assert_contains "$(sib log --oneline topic/a)" 'hidden' 'unfiltered log keeps unnamed nodes'
flat=$(sib log --refs-only --oneline)
assert_eq 3 "$(awk 'END { print NR }' <<<"$flat")" 'one row per named chain, including siblings'
assert_contains "$flat" '(-dash, topic/a)' 'aliases share a row'
assert_eq 2 "$(sib log --refs-only --oneline topic/a | awk 'END { print NR }')" 'explicit tip limits saved nodes'
assert_eq 2 "$(sib log --refs-only --graph | grep -c -e '^├─' -e '^└─')" 'fork survives hidden intermediate node'
assert_eq "$mid" "$(sib log --refs-only --json "$root..$a" | jq -r '.[0].parent')" 'JSON keeps original parent'
assert_eq '' "$(sib log --refs-only --graph "$mid^!")" 'unnamed range is empty'

for flag in -l -v -lv --list; do
    expect_fail "log rejects $flag" sib log "$flag"
done
expect_fail 'save rejects -l' sib save -l
sib save -d -- -dash
expect_fail 'deletion still removes saved names' sib rev-parse conv/-dash
sib save topic/a "$b" 2>/dev/null
assert_eq "$b" "$(sib rev-parse topic/a)" 'saving still updates existing names'
test_done
