#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='sibwebd, the web viewer (needs go)'
. "$(dirname "$0")/test-lib.sh"

(cd "$SOURCE_DIR/webd" && go build -buildvcs=false -o "$RUNTIME/sibwebd" .) || fail 'builds'
pass 'builds'

sib init 2>/dev/null
tip=$(printf '%s\n' \
    '{"role":"user","content":"a\n<b>"}' \
    '{"type":"reasoning","summary":"why it is longer than the header"}' \
    '{"type":"function_call","name":"f","x:key":"a value longer than the header","content":"{}"}' \
    '{"type":"message","role":"assistant","content":"later"}' | sib chain-jsonl)
root=$(sib rev-parse "$tip~3")
call=$(sib rev-parse "$tip~1")
why=$(sib rev-parse "$tip~2")
sib update-ref refs/conv/topic/a "$tip" ''

port=$((20000 + RANDOM % 20000))
url=http://127.0.0.1:$port
sibwebd -l "127.0.0.1:$port" &
webd=$!
trap 'kill $webd 2>/dev/null || :; cleanup' EXIT
curl -s --retry 10 --retry-connrefused --retry-delay 1 -o /dev/null "$url/"

assert_contains "$(curl -sS "$url/")" '/c/&lt;chain&gt;' 'the index shows the usage'

html=$(curl -sS "$url/c/$tip")
assert_contains "$html" "<pre id=\"$root\">" 'every trace has an anchor'
text=$(sed 's/<[^>]*>//g' <<<"$html")
assert_contains "$text" "${root:0:12} user"$'\na\n&lt;b&gt;' 'shows a header line, then content'
assert_contains "$text" "${call:0:12} f function_call a value ..."$'\n{}' 'cuts a long value'
assert_contains "$text" "${why:0:12} reasoning"$'\nwhy it is longer than the header' \
    'shows a summary as text if there is no content'
assert_eq "$html" "$(curl -sS "$url/c/topic/a")" 'takes a name too'

folded=$(sed -n '/<details>/,/<\/details>/p' <<<"$html")
assert_contains "$folded" '<summary>2 steps</summary>' 'folds what is between two messages'
assert_contains "$folded" "<pre id=\"$call\">" 'keeps a call in the fold'
assert_not_contains "$folded" "<pre id=\"$tip\">" 'does not fold a message'

html=$(curl -sS "$url/c/$root..topic/a")
assert_not_contains "$html" "<pre id=\"$root\">" 'takes a range'
assert_contains "$html" "<pre id=\"$tip\">" 'a range ends at its tip'

test_done
