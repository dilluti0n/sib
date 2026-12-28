#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='Log graph and JSON output for saved and unnamed chains'
. "$(dirname -- "$0")/test-lib.sh"

sib init >/dev/null 2>&1
assert_eq '' "$(sib log --graph --all)" 'empty store has no graph'
assert_eq '[]' "$(sib log --json --all)" 'empty JSON log is an array'
root=$(sib chain-jsonl <<<'{"role":"user","content":"start"}')
a=$(sib chain-jsonl -p "$root" <<<'{"role":"assistant","content":"first"}')
b=$(sib chain-jsonl -p "$root" <<<'{"role":"assistant","content":"second"}')
assert_eq 2 "$(sib log --jsonl --oneline "$b" | jq -s length)" 'unnamed tip needs no refs'
assert_eq '' "$(sib ls-refs)" 'reading the log creates no refs'

sib save topic/a "$a" 2>/dev/null
sib save alias "$a" 2>/dev/null
sib update-ref --no-deref HEAD "$b"
rows=$(sib log --jsonl --oneline --all)
assert_eq 3 "$(jq -s length <<<"$rows")" 'shared root appears once'
assert_eq "$root" "$(jq -r 'select(.parent==null).hash' <<<"$rows")" 'root has null parent'
assert_eq "$b" "$(jq -r 'select(.head).hash' <<<"$rows")" 'detached HEAD included'
assert_eq 'alias topic/a' "$(jq -r --arg a "$a" 'select(.hash==$a).names|join(" ")' <<<"$rows")" 'all names shown'
assert_eq 2 "$(sib log --jsonl --oneline topic/a | jq -s length)" 'explicit tip limits traversal'
assert_eq 3 "$(sib log --all --jsonl --oneline "$a" | jq -s length)" 'explicit and saved tips combine'
graph=$(sib log --graph --all)
assert_eq 2 "$(grep -c -e '^├─' -e '^└─' <<<"$graph")" 'indent only at fork'
assert_contains "$graph" '(alias, topic/a)' 'graph shows both names on a shared tip'
assert_eq 2 "$(sib log --graph topic/a | awk 'END { print NR }')" 'named graph excludes sibling branch'
assert_eq "$(jq -sc . <<<"$rows")" "$(sib log --json --oneline --all | jq -c .)" 'brief JSON matches brief JSONL'
assert_eq 'start second' "$(sib log --json | jq -r 'map(.trace.content)|join(" ")')" 'JSON defaults to HEAD and retains traces'
assert_eq "$root" "$(sib log --json "$root..$a" | jq -r '.[0].parent')" 'range preserves excluded parent in JSON'
assert_contains "$(sib log --graph "$root..$a")" 'first' 'graph displays range without parent'
assert_eq 3 "$(sib log --all --oneline | awk 'END { print NR }')" 'plain log can include all tips'
expect_fail 'conflicting JSON formats rejected' sib log --jsonl --json
assert_eq null "$(sib log --json "$root..$a" | jq '.[0].graph_parent')" 'range starts at a graph root'

mid=$(sib chain-jsonl -p "$a" <<<'{"role":"user","content":"middle"}')
left=$(sib chain-jsonl -p "$mid" <<<'{"role":"assistant","content":"left"}')
right=$(sib chain-jsonl -p "$a" <<<'{"role":"assistant","content":"right"}')
rows=$(sib log --ends --json "$left" "$right")
assert_eq 'left right start' "$(jq -r 'map(.trace.content)|sort|join(" ")' <<<"$rows")" 'ends leave out forks'
assert_eq "$mid" "$(jq -r --arg l "$left" '.[]|select(.hash==$l).parent' <<<"$rows")" 'filtered JSON keeps original parent'
assert_eq "$root" "$(jq -r --arg l "$left" '.[]|select(.hash==$l).graph_parent' <<<"$rows")" 'graph parent skips hidden chains'
graph=$(sib log --ends --graph "$left" "$right")
assert_eq 2 "$(grep -c -e '^├─' -e '^└─' <<<"$graph")" 'graph reconnects tips to root'
rows=$(sib log --ends --graph --json "$left" "$right")
assert_eq "$(jq -c . <<<"$rows")" "$(sib log --jsonl --graph --ends "$left" "$right" | jq -sc .)" 'graph JSON and JSONL agree'
assert_eq "$(sed -E 's/^.*message: /message: /' <<<"$graph")" \
    "$(jq -r '.[].summary' <<<"$rows")" 'JSON follows graph order'
assert_eq "$(sib log --ends --json "$left" "$right" | jq -c 'sort_by(.hash)')" \
    "$(jq -c 'sort_by(.hash)' <<<"$rows")" 'graph order does not change JSON fields'
assert_eq "$a $left" "$(sib log --ends --jsonl "$root..$left" | jq -sr 'map(.hash)|join(" ")')" 'ends are relative to the range'
assert_eq "$a" "$(sib log --refs-only --ends --jsonl "$root..$left" | jq -r .hash)" 'refs-only narrows ends'

sib update-ref refs/webd/HEAD "$left"
sib update-ref refs/webd/HEAD "$right"
rows=$(sib log --reflog=refs/webd/HEAD --ends --json)
assert_eq 'left right start' "$(jq -r 'map(.trace.content)|sort|join(" ")' <<<"$rows")" 'walk past and present tips without adding HEAD'
assert_eq 6 "$(sib log --reflog=refs/webd/HEAD --all --json | jq length)" 'reflog combines with all'
assert_eq 3 "$(sib log --reflog=topic/a --reflog=HEAD --json | jq length)" 'multiple named reflogs combine'
assert_eq 6 "$(sib log --reflog=refs/webd/HEAD --json "$b" | jq length)" 'reflog combines with explicit tips'
expect_fail 'empty reflog name rejected' sib log --reflog=

esc=$(sib chain-jsonl -p "$b" <<<'{"role":"tool","content":"x\u001b]99;p=?;\u0007y\tz\r\u009bw\nnext"}')
assert_eq 0 "$(sib log "$esc" | tr -d '\t\n' | LC_ALL=C grep -c '[[:cntrl:]]')" 'text log escapes control characters'
assert_contains "$(sib log "$esc")" $'x^[]99;p=?;^Gy\tz^MM-^[w\nnext' 'text log keeps tab and newline'
assert_contains "$(sib log --oneline "$esc")" 'x^[]99;p=?;^Gy z M-^[w' 'oneline log escapes control characters'
assert_eq $'x\e]99;p=?;\ay\tz\r\xc2\x9bw\nnext' "$(sib log --json "$esc^!" | jq -j '.[0].trace.content')" 'JSON keeps raw content'
test_done
