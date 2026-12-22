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
    '{"type":"function_call","name":"f","x:key":"a value longer than the header","content":"{\"cmd\":\n<x>}"}' \
    '{"type":"message","role":"assistant","content":"**later** <file> [x](javascript:alert(1)) 1~2, 3~4\n\n|a|\n|-|\n|b|"}' | sib chain-jsonl)
root=$(sib rev-parse "$tip~3")
call=$(sib rev-parse "$tip~1")
why=$(sib rev-parse "$tip~2")
sib update-ref refs/conv/topic/a "$tip" ''

port=$((20000 + RANDOM % 20000))
url=http://127.0.0.1:$port
sibwebd -l "127.0.0.1:$port" &
webd=$!
# cleanup exits with the status it finds in $?
trap 'status=$?; set +e; kill $webd 2>/dev/null; (exit $status); cleanup' EXIT
curl -s --retry 10 --retry-connrefused --retry-delay 1 -o /dev/null "$url/"

assert_contains "$(curl -sS "$url/")" '<form action="/">' 'the index is a form to start'

html=$(curl -sS "$url/?r=$tip")
assert_contains "$html" "id=\"$root\">" 'every trace has an anchor'
assert_contains "$html" "<div class=\"trace user\" id=\"$root\">" 'marks who wrote a message'
text=$(sed 's/<[^>]*>//g' <<<"$html")
assert_contains "$text" $'\na\n&lt;b&gt;\n'"user ${root:0:12}" 'shows a message, then its metadata'
assert_contains "$text" "f function_call a value ... ${call:0:12}" 'cuts a long value'
assert_contains "$html" '<span class="preview">{&#34;cmd&#34;: &lt;x&gt;}</span>' 'lists a step in one line'
assert_contains "$text" $'\nwhy it is longer than the header\n\n'"reasoning ${why:0:12}" \
    'shows a summary as text if there is no content'
assert_contains "$html" '<strong>later</strong> &lt;file&gt;' 'renders an answer, but not HTML in it'
assert_contains "$html" '1~2, 3~4' 'keeps tildes'
assert_contains "$html" '<td>b</td>' 'renders a table'
assert_not_contains "$html" 'javascript:' 'drops a javascript: link'
assert_eq "$html" "$(curl -sS "$url/?r=topic/a")" 'takes a name too'

assert_contains "$html" "<details class=\"trace\" id=\"$call\">" 'folds a call'
assert_contains "$html" "<div class=\"trace assistant\" id=\"$tip\">" 'does not fold a message'

html=$(curl -sS "$url/?r=$root..topic/a")
assert_not_contains "$html" "id=\"$root\">" 'takes a range'
assert_contains "$html" "id=\"$tip\">" 'a range ends at its tip'

# The display, the new id and the errors, one after another
head=$(sib rev-parse HEAD 2>&1 || :)
answer=$(curl -sS --data-binary 'more' "$url/?r=$tip" | tr '\0' '\n')
new=$(sed -n 's/^id //p' <<<"$answer")
assert_eq $'mock assistant\n\nid '"$new" "$answer" 'ask streams the display, then gives the id'
assert_eq "$tip" "$(sib rev-parse "$new~2")" 'ask continues the chain'
assert_contains "$(curl -sS "$url/?r=$tip..$new")" 'mock assistant' 'the range has the new turns'
assert_eq "$head" "$(sib rev-parse HEAD 2>&1 || :)" 'ask leaves HEAD alone'
answer=$(curl -sS --data-binary 'new' "$url/" | tr '\0' '\n')
assert_eq 2 "$(commit_count "$(sed -n 's/^id //p' <<<"$answer")")" 'ask with no parent starts a conversation'
again=$(curl -sS -X POST "$url/?r=$new" | tr '\0' '\n' | sed -n 's/^id //p')
assert_eq "$new" "$(sib rev-parse "$again~1")" 'an empty question sends the chain again'
blank=$(curl -sS --data-binary ' ' "$url/?r=$new" | tr '\0' '\n' | sed -n 's/^id //p')
assert_eq ' ' "$(sib show "$blank~1:content")" 'a blank question is sent as it is'
assert_contains "$(curl -sS --data-binary x "$url/?r=$root..$tip" | tr '\0' '\n')" 'bad parent' 'ask takes no range'
assert_contains "$(curl -sS --data-binary x "$url/?r=nothing" | tr '\0' '\n')" 'bad parent' 'ask reports an error'

test_done
