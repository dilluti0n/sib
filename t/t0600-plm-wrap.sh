#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='plm-wrap (real plm-wrap, not the mock)'

. "$(dirname -- "$0")/test-lib.sh"

sib init >/dev/null 2>&1

PLM_WRAP="$SOURCE_DIR/plm-wrap"

raw_response='{
  "id": "resp_1", "object": "response", "status": "completed", "model": "m1",
  "output": [
    {"type": "reasoning", "id": "rs_1", "status": "completed",
     "summary": [{"type": "summary_text", "text": "a"}, {"type": "summary_text", "text": "b"}],
     "encrypted_content": "ENC"},
    {"type": "function_call", "id": "fc_1", "status": "completed",
     "call_id": "call_1", "name": "get_weather", "arguments": "{\"city\":\"Seoul\"}"},
    {"type": "web_search_call", "id": "ws_1", "status": "completed"},
    {"type": "message", "id": "msg_1", "status": "incomplete", "role": "assistant",
     "content": [{"type": "output_text", "text": "x", "annotations": []},
                 {"type": "output_text", "text": "y", "annotations": []}]}
  ]
}'

assert_eq \
    "$(jq -c . <<'EOF'
{"type":"reasoning","summary":"a\n\nb","encrypted_content":"ENC","sib:model":"m1"}
{"type":"function_call","call_id":"call_1","name":"get_weather","content":"{\"city\":\"Seoul\"}","sib:model":"m1"}
{"type":"message","role":"assistant","content":"x\n\ny","status":"incomplete","sib:model":"m1"}
EOF
)" \
    "$("$PLM_WRAP" -f response -t plm <<<"$raw_response")" \
    "plm-wrap maps each output item to one plm line"

llama_response='{"model": "m1", "output": [
  {"type": "reasoning", "summary": [], "encrypted_content": "", "status": "completed",
   "content": [{"type": "reasoning_text", "text": "think"}]}]}'

llama_trace='{"type":"reasoning","summary":"","content":"think","sib:model":"m1"}'

assert_eq \
    "$llama_trace" \
    "$("$PLM_WRAP" -f response -t plm <<<"$llama_response")" \
    "plm-wrap stores raw reasoning_text in content"

assert_eq \
    '[{"type":"reasoning","summary":[],"content":[{"type":"reasoning_text","text":"think"}]}]' \
    "$(PLM_MODEL=m PLM_USE_STREAM=false "$PLM_WRAP" -f plm -t request <<<"$llama_trace" | jq -c .input)" \
    "plm-wrap replays raw reasoning as reasoning_text content"

assert_eq \
    '[]' \
    "$(printf '%s\n' '{"type":"reasoning","summary":"x","encrypted_content":""}' |
        PLM_MODEL=m PLM_USE_STREAM=false "$PLM_WRAP" -f plm -t request | jq -c .input)" \
    "plm-wrap does not replay a summary alone"

assert_eq \
    '{"type":"message","role":"user","content":"hi\n"}' \
    "$(printf 'hi\n' | "$PLM_WRAP" -f text -t plm)" \
    "plm-wrap text input is a typed user message"

plm_chain='{"type":"message","role":"user","content":"q","sib:model":"m1"}
{"type":"reasoning","id":"rs_1","summary":"a","encrypted_content":"ENC"}
{"type":"reasoning","summary":"","encrypted_content":"ENC2"}
{"type":"reasoning","summary":"no enc"}
{"type":"function_call","call_id":"call_1","name":"f","content":"{}","status":"completed"}
{"type":"function_call_output","call_id":"call_1","name":"f","content":"out"}
{"type":"web_search_call","content":"skip"}'

assert_eq \
    "$(jq -c . <<'EOF'
[{"type":"message","role":"user","content":"q"},
 {"type":"reasoning","summary":[{"type":"summary_text","text":"a"}],"encrypted_content":"ENC"},
 {"type":"reasoning","summary":[],"encrypted_content":"ENC2"},
 {"type":"function_call","call_id":"call_1","name":"f","arguments":"{}"},
 {"type":"function_call_output","call_id":"call_1","output":"out"}]
EOF
)" \
    "$(PLM_MODEL=m PLM_USE_STREAM=false "$PLM_WRAP" -f plm -t request <<<"$plm_chain" | jq -c .input)" \
    "plm-wrap builds request input from per-type whitelist"

assert_eq \
    '[{"type":"message","role":"assistant","content":"a"},{"type":"message","role":"user","content":"q"}]' \
    "$(printf '%s\n' '{"role":"assistant","content":"a","model":"m"}' '{"role":"user","content":"q"}' |
        PLM_MODEL=m PLM_USE_STREAM=false "$PLM_WRAP" -f plm -t request | jq -c .input)" \
    "plm-wrap treats lines without type as messages"

refusal='{"model": "m1", "output": [
  {"type": "reasoning", "summary": [], "encrypted_content": "ENC"},
  {"type": "message", "role": "assistant", "content": [
    {"type": "output_text", "text": "Well,"}, {"type": "refusal", "refusal": "I cannot help"}]}]}'
status=0
out=$("$PLM_WRAP" -f response -t plm <<<"$refusal" 2>"$TMPDIR_ROOT/err") || status=$?
assert_eq '5:' "$status:$out" "plm-wrap fails on a refusal with nothing on stdout"
assert_contains "$(<"$TMPDIR_ROOT/err")" 'refused: I cannot help' "plm-wrap reports the refusal"
status=0
out=$(sed 's/"type": "refusal"/"type": "new"/' <<<"$refusal" |
    "$PLM_WRAP" -f response -t plm 2>"$TMPDIR_ROOT/err") || status=$?
assert_eq '5:' "$status:$out" "plm-wrap fails on message content it does not know"
assert_contains "$(<"$TMPDIR_ROOT/err")" 'unsupported message content: {"type":"new","refusal":"I cannot help"}' \
    "plm-wrap shows the unknown message content"

response_chain=$("$PLM_WRAP" -f response -t plm <<<"$raw_response" | sib chain-jsonl)

assert_eq "3" "$(commit_count "$response_chain")" \
    "one response with three known items chains three commits"

tools_file="$TMPDIR_ROOT/tools.json"
printf '%s' '[{"type":"function","name":"f","parameters":{"type":"object","properties":{}}}]' >"$tools_file"

tool_request=$(printf '%s\n' '{"type":"message","role":"user","content":"q"}' |
    PLM_MODEL=m PLM_USE_STREAM=false PLM_TOOLS="$TMPDIR_ROOT" "$PLM_WRAP" -f plm -t request)

assert_eq "$(jq -c . "$tools_file")" "$(jq -c .tools <<<"$tool_request")" \
    "plm-wrap reads tools.json from PLM_TOOLS"

assert_eq "null" \
    "$(printf '%s\n' '{"content":"q"}' |
        PLM_MODEL=m PLM_USE_STREAM=false "$PLM_WRAP" -f plm -t request | jq -c .tools)" \
    "plm-wrap omits tools when PLM_TOOLS is unset"

printf '{}' >"$tools_file"
assert_eq "false" "$(jq -c .store <<<"$tool_request")" \
    "plm-wrap sends store false"

assert_eq '{"summary":"auto"}' "$(jq -c .reasoning <<<"$tool_request")" \
    "plm-wrap asks for reasoning summaries"

expect_input_fail \
    "plm-wrap rejects tools that are not an array" \
    '{"content":"q"}' \
    env PLM_MODEL=m PLM_USE_STREAM=false PLM_TOOLS="$TMPDIR_ROOT" \
    "$PLM_WRAP" -f plm -t request

rm "$tools_file"
err=$({ yes '{"content":"q"}' | head -n 100000 |
        PLM_MODEL=m PLM_TOOLS="$TMPDIR_ROOT" "$PLM_WRAP" -f plm -t request >/dev/null; } 2>&1) || :
assert_eq "err: $tools_file: cannot read tools" "$err" \
    "plm-wrap reports an unreadable PLM_TOOLS in one line"

expect_input_fail \
    "plm-wrap requires PLM_MODEL for request" \
    '{"content":"q"}' \
    env -u PLM_MODEL "$PLM_WRAP" -f plm -t request

test_done
