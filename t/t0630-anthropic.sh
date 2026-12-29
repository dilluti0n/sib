#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='Anthropic Messages backend with fake curl'
. "$(dirname "$0")/test-lib.sh"

sib init >/dev/null 2>&1
cp "$SOURCE_DIR/plm-anthropic" "$RUNTIME/"
sib config set sib.vendor anthropic
sib config set vendor.anthropic.apiCmd 'sib plm anthropic'
sib config set vendor.anthropic.endpoint https://fake.invalid/v1/messages
sib config set vendor.anthropic.model claude-test
export FIX=$TMPDIR_ROOT PLM_HEADER_CMD="echo x-api-key: fake" PLM_TOOLS="$SOURCE_DIR/tools"
cat >"$RUNTIME/curl" <<'EOF'
#!/usr/bin/env bash
set -eu
while (($#)); do
    case $1 in
        -H) cat "${2#@}" >"$FIX/headers" ;;
    esac
    shift
done
cat >"$FIX/request"
printf 'HTTP/1.1 %s X\r\nContent-Type: %s\r\n\r\n' "${STATUS:-200}" "${CTYPE:-application/json}"
cat "$FIX/body"
EOF
chmod +x "$RUNTIME/curl"

cat >"$FIX/body" <<'EOF'
{"model":"claude-test","stop_reason":"end_turn","content":[{"type":"text","text":"hi"}]}
EOF
assert_eq hi "$(printf hello | PLM_USE_STREAM=false sib ask)" 'non-streaming display'
assert_eq hi "$(sib show HEAD:content)" 'ask stores the response'
assert_contains "$(<"$FIX/headers")" 'x-api-key: fake' 'Anthropic authentication'
assert_contains "$(<"$FIX/headers")" 'anthropic-version: 2023-06-01' 'API version'
assert_eq '["claude-test",false,"hello","object"]' \
    "$(jq -c '[.model,.stream,.messages[0].content[0].text,.tools[0].input_schema.type]' "$FIX/request")" \
    'model, streaming, text and tool schema reach the request'

# One cache breakpoint, on the last block
cache_points() {
    jq -c '[paths(type == "object" and has("cache_control")) | map(tostring) | join(".")]' "$FIX/request"
}
assert_eq '["messages.0.content.0"]' "$(cache_points)" 'marks the last block for caching'
chain=$(printf '%s\n' '{"type":"reasoning","summary":"t","anthropic:signature":"s"}' |
    sib chain-jsonl -p HEAD)
sib rev-jsonl "$chain" | sib plm anthropic 3>/dev/null >/dev/null
assert_eq '[]' "$(cache_points)" 'a thinking block takes no breakpoint'

# Leading system messages go to the top-level field. Anthropic takes a
# later one only between a user turn and the reply to it.
shape() {
    jq -c '[[.system[]?.text], (.messages[] | [.role, (.content[] | .text // .type)])]' "$FIX/request"
}
msg() {
    printf '{"type":"message","role":"%s","content":"%s"}\n' "$1" "$2"
}
call='{"type":"function_call","call_id":"c","name":"bash","content":"{}"}'
output='{"type":"function_call_output","call_id":"c","content":"ok"}'
{ msg system s1; msg developer s2; msg user u1; msg assistant a1
  msg system s3; msg user u2; } | sib plm anthropic 3>/dev/null >/dev/null
assert_eq '[["s1","s2"],["user","u1"],["assistant","a1"],["user","u2"],["system","s3"]]' \
    "$(shape)" 'a system message after a reply goes after the next user turn'
assert_eq '["messages.3.content.0"]' "$(cache_points)" 'marks a last system message for caching'
{ msg user u1; msg system s1; msg user u2; msg system s2; msg assistant a1; msg user u3; } |
    sib plm anthropic 3>/dev/null >/dev/null
assert_eq '[[],["user","u1","u2"],["system","s1","s2"],["assistant","a1"],["user","u3"]]' \
    "$(shape)" 'system messages within a user turn go to its end'
{ msg user u1; echo "$call"; msg system s1; echo "$output"; } | sib plm anthropic 3>/dev/null >/dev/null
assert_eq '[[],["user","u1"],["assistant","tool_use"],["user","tool_result"],["system","s1"]]' \
    "$(shape)" 'a system message does not split a tool call from its output'
{ msg system ''; msg user u1; msg assistant ' \n'; msg system s1; msg assistant ''; msg user u2; } |
    sib plm anthropic 3>/dev/null >/dev/null
assert_eq '[[],["user","u1","u2"],["system","s1"]]' "$(shape)" \
    'blank text is left out, and does not end a user turn'

export CTYPE=text/event-stream
cat >"$FIX/body" <<'EOF'
event: message_start
data: {"type":"message_start","message":{"model":"claude-test"}}

data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}
data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"why"}}
data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig"}}
data: {"type":"content_block_stop","index":0}
data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"c1","name":"bash","input":{}}}
data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"command\":"}}
data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"\"pwd\"}"}}
data: {"type":"content_block_stop","index":1}
data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}
data: {"type":"message_stop"}
EOF
items=$(sib rev-jsonl HEAD | sib plm anthropic 3>"$FIX/display")
assert_contains "$(<"$FIX/display")" why 'shows thinking'
assert_eq '{"command":"pwd"}' "$(jq -r 'select(.type=="function_call").content' <<<"$items")" \
    'assembles tool JSON fragments'
chain=$(printf '%s\n' "$items" '{"type":"function_call_output","call_id":"c1","content":"cwd"}' | sib chain-jsonl -p HEAD)
sib rev-jsonl "$chain" | sib plm anthropic 3>/dev/null >/dev/null
assert_eq '["sig","pwd","c1"]' "$(jq -c '[.messages[1].content[1].signature,.messages[1].content[2].input.command,.messages[2].content[0].tool_use_id]' "$FIX/request")" \
    'groups assistant blocks and restores signature and tool result'
assert_eq '["message","message","function_call","function_call_output"]' \
    "$(sib rev-jsonl "$chain" | PLM_MODEL=m "$SOURCE_DIR/plm-wrap" -f plm -t request | jq -c '[.input[].type]')" \
    'OpenAI can continue an Anthropic tool exchange without the signature'

# Redacted thinking arrives whole in content_block_start and must be
# replayed verbatim, in order, but never shown or sent to OpenAI.
cat >"$FIX/body" <<'EOF'
data: {"type":"message_start","message":{"model":"claude-test"}}
data: {"type":"content_block_start","index":0,"content_block":{"type":"redacted_thinking","data":"EmwKAhgBEgy+/="}}
data: {"type":"content_block_stop","index":0}
data: {"type":"content_block_start","index":1,"content_block":{"type":"thinking","thinking":"","signature":""}}
data: {"type":"content_block_delta","index":1,"delta":{"type":"thinking_delta","thinking":"line\n\n "}}
data: {"type":"content_block_delta","index":1,"delta":{"type":"signature_delta","signature":"sig2"}}
data: {"type":"content_block_stop","index":1}
data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"c2","name":"bash","input":{}}}
data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"command\":\"ls\"}"}}
data: {"type":"content_block_stop","index":2}
data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}
data: {"type":"message_stop"}
EOF
items=$(sib rev-jsonl HEAD | sib plm anthropic 3>"$FIX/display")
assert_eq '[{"anthropic:data":"EmwKAhgBEgy+/="},{"summary":"line\n\n ","anthropic:signature":"sig2"}]' \
    "$(jq -sc 'map(select(.type == "reasoning") | del(.type, .["sib:model"]))' <<<"$items")" \
    'keeps redacted data and exact thinking text'
assert_not_contains "$(<"$FIX/display")" EmwK 'does not display redacted data'
chain=$(printf '%s\n' "$items" '{"type":"function_call_output","call_id":"c2","content":"f"}' | sib chain-jsonl -p HEAD)
sib rev-jsonl "$chain" | sib plm anthropic 3>/dev/null >/dev/null
assert_eq '[{"type":"redacted_thinking","data":"EmwKAhgBEgy+/="},{"type":"thinking","thinking":"line\n\n ","signature":"sig2"},"tool_use"]' \
    "$(jq -c '.messages[-2].content | map(select(.type != "text")) | .[0:2] + [.[2].type]' "$FIX/request")" \
    'replays redacted and signed thinking before the tool call'
req=$(sib rev-jsonl "$chain" | PLM_MODEL=m "$SOURCE_DIR/plm-wrap" -f plm -t request)
assert_not_contains "$req" EmwK 'redacted data does not reach OpenAI'
assert_not_contains "$req" sig2 'signature does not reach OpenAI'

# Replay OpenAI traces without sending its opaque reasoning to Anthropic.
raw='{"model":"gpt-test","output":[{"type":"reasoning","encrypted_content":"secret"},{"type":"function_call","call_id":"a","name":"bash","arguments":"{}"}]}'
openai=$("$SOURCE_DIR/plm-wrap" -f response -t plm <<<"$raw")
chain=$(printf '%s\n' "$openai" '{"type":"function_call_output","call_id":"a","content":"ok"}' | sib chain-jsonl -p HEAD~1)
sib rev-jsonl "$chain" | PLM_THINKING='{"type":"adaptive"}' sib plm anthropic 3>/dev/null >/dev/null
assert_eq '["adaptive","text","tool_use","tool_result"]' \
    "$(jq -c '[.thinking.type,.messages[].content[].type]' "$FIX/request")" \
    'Anthropic can continue an OpenAI tool exchange without encrypted reasoning'

# Ids from other vendors may use characters Anthropic refuses.
long=call_$(printf '%070d' 0)
chain=$(printf '%s\n' \
    "{\"type\":\"function_call\",\"call_id\":\"call_a|fc_b\",\"name\":\"bash\",\"content\":\"{}\"}" \
    '{"type":"function_call_output","call_id":"call_a|fc_b","content":"ok"}' \
    "{\"type\":\"function_call\",\"call_id\":\"$long\",\"name\":\"bash\",\"content\":\"{}\"}" \
    "{\"type\":\"function_call_output\",\"call_id\":\"$long\",\"content\":\"ok\"}" |
    sib chain-jsonl -p HEAD~1)
sib rev-jsonl "$chain" | sib plm anthropic 3>/dev/null >/dev/null
assert_eq "[\"call_a_fc_b\",\"call_a_fc_b\",\"$long\",\"$long\"]" \
    "$(jq -c '[.messages[].content[] | .id // .tool_use_id // empty]' "$FIX/request")" \
    'tool ids are mapped to what Anthropic accepts, alike on both ends'

# An unterminated OSC from the model would eat the terminal output after it
cat >"$FIX/body" <<'EOF'
data: {"type":"message_start","message":{"model":"claude-test"}}
data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"x\u001b]9;\ty"}}
data: {"type":"content_block_stop","index":0}
data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}
data: {"type":"message_stop"}
EOF
items=$(sib rev-jsonl HEAD | sib plm anthropic 3>"$FIX/display")
assert_eq $'x^[]9;\ty' "$(<"$FIX/display")" \
    'shows control characters of a stream in caret notation'
assert_eq $'x\033]9;\ty' "$(jq -r .content <<<"$items")" \
    'keeps control characters in the response'

printf '%s\n' '{"model":"m","stop_reason":"end_turn","content":[{"type":"text","text":"x\u001b]9;y"}]}' >"$FIX/body"
CTYPE=application/json sib plm anthropic < <(sib rev-jsonl HEAD) >/dev/null 3>"$FIX/display"
assert_eq 'x^[]9;y' "$(<"$FIX/display")" \
    'shows control characters of a JSON response in caret notation'

printf '<h1>overloaded</h1>' >"$FIX/body"
assert_contains "$(STATUS=529 CTYPE=text/html sib plm anthropic < <(sib rev-jsonl HEAD) 2>&1 3>/dev/null)" \
    '<h1>overloaded</h1>' 'reports an error body that is not JSON'

rm -f "$FIX/request"
expect_fail 'fails when the header command prints nothing' \
    env PLM_HEADER_CMD='false | sed p' sib plm anthropic < <(sib rev-jsonl HEAD)
[[ ! -e $FIX/request ]] || fail 'no request is sent without auth headers'
pass 'no request is sent without auth headers'

printf 'data: {"type":"error","error":{"message":"busy"}}\n' >"$FIX/body"
expect_fail 'rejects stream errors' sib plm anthropic < <(sib rev-jsonl HEAD)
printf 'data: {"type":"message_start","message":{"model":"m"}}\n' >"$FIX/body"
expect_fail 'rejects truncated streams' sib plm anthropic < <(sib rev-jsonl HEAD)

# Only a known stop reason ends a whole answer. A refusal may come with
# no content, or cut a block short.
stop() {
    printf '{"type":"message_delta","delta":{"stop_reason":"%s","stop_details":%s}}' "$1" "${2:-null}"
}
refusal=$(stop refusal '{"type":"refusal","explanation":"flagged"}')
start='{"type":"message_start","message":{"model":"m","content":[]}}'
text='{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"part"}}'
end='{"type":"content_block_stop","index":0}'
head=$(sib rev-parse HEAD)
printf 'data: %s\n' "$start" "$refusal" '{"type":"message_stop"}' >"$FIX/body"
expect_fail 'rejects an empty refusal' sib ask -r
assert_contains "$(sib ask -r 2>&1 || :)" 'unexpected stop reason: refusal: flagged' \
    'reports why the model refused'
printf 'data: %s\n' "$start" "$text" "$refusal" '{"type":"message_stop"}' >"$FIX/body"
expect_fail 'rejects a refusal after partial text' sib ask -r
assert_contains "$(sib ask -r 2>&1 || :)" 'unexpected stop reason: refusal: flagged' \
    'reports a refusal that leaves a block open'
printf 'data: %s\n' "$start" "$text" "$end" "$(stop new_reason)" '{"type":"message_stop"}' >"$FIX/body"
expect_fail 'rejects an unknown stop reason' sib ask -r
printf 'data: %s\n' "$start" "$text" "$(stop end_turn)" '{"type":"message_stop"}' >"$FIX/body"
expect_fail 'rejects a block left open' sib ask -r
assert_eq "$head" "$(sib rev-parse HEAD)" 'a rejected response leaves HEAD alone'

unset CTYPE
printf '{"model":"m","stop_reason":"max_tokens","content":[{"type":"tool_use"}]}' >"$FIX/body"
expect_fail 'never runs a truncated tool call' sib ask -r
printf '{"model":"m","stop_reason":"end_turn","content":[{"type":"new","x":1}]}' >"$FIX/body"
assert_contains "$(sib ask -r 2>&1 || :)" 'unsupported content block: {"type":"new","x":1}' \
    'shows a content block it does not know'

# The last block is not necessarily the tool call.
printf '%s\n' '{"model":"m","stop_reason":"tool_use","content":[{"type":"tool_use","name":"unavailable","input":{},"id":"c"},{"type":"text","text":"later"}]}' >"$FIX/body"
status=0
sib ask -r >/dev/null 2>&1 || status=$?
assert_eq 10 "$status" 'ask notices a tool call followed by text'

test_done
