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
export FIX=$TMPDIR_ROOT PLM_API_KEY=fake PLM_TOOLS="$SOURCE_DIR/contrib/tools/tools.json"
cat >"$RUNTIME/curl" <<'EOF'
#!/usr/bin/env bash
set -eu
while (($#)); do
    case $1 in
        -D) echo "Content-Type: ${CTYPE:-application/json}" >"$2" ;;
        -H) cp "${2#@}" "$FIX/headers" ;;
    esac
    shift
done
cat >"$FIX/request"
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

# Replay OpenAI traces without sending its opaque reasoning to Anthropic.
raw='{"model":"gpt-test","output":[{"type":"reasoning","encrypted_content":"secret"},{"type":"function_call","call_id":"a","name":"bash","arguments":"{}"}]}'
openai=$("$SOURCE_DIR/plm-wrap" -f response -t plm <<<"$raw")
chain=$(printf '%s\n' "$openai" '{"type":"function_call_output","call_id":"a","content":"ok"}' | sib chain-jsonl -p HEAD~1)
sib rev-jsonl "$chain" | PLM_THINKING='{"type":"adaptive"}' sib plm anthropic 3>/dev/null >/dev/null
assert_eq '["adaptive","text","tool_use","tool_result"]' \
    "$(jq -c '[.thinking.type,.messages[].content[].type]' "$FIX/request")" \
    'Anthropic can continue an OpenAI tool exchange without encrypted reasoning'

rm -f "$FIX/request"
expect_fail 'fails when the header command prints nothing' \
    env PLM_HEADER_CMD='false | sed p' sib plm anthropic < <(sib rev-jsonl HEAD)
[[ ! -e $FIX/request ]] || fail 'no request is sent without auth headers'
pass 'no request is sent without auth headers'

printf 'data: {"type":"error","error":{"message":"busy"}}\n' >"$FIX/body"
expect_fail 'rejects stream errors' sib plm anthropic < <(sib rev-jsonl HEAD)
printf 'data: {"type":"message_start","message":{"model":"m"}}\n' >"$FIX/body"
expect_fail 'rejects truncated streams' sib plm anthropic < <(sib rev-jsonl HEAD)
unset CTYPE
printf '{"model":"m","stop_reason":"max_tokens","content":[{"type":"tool_use"}]}' >"$FIX/body"
expect_fail 'never runs a truncated tool call' sib ask -r

# The last block is not necessarily the tool call.
printf '%s\n' '{"model":"m","stop_reason":"tool_use","content":[{"type":"tool_use","name":"unavailable","input":{},"id":"c"},{"type":"text","text":"later"}]}' >"$FIX/body"
status=0
sib ask -r >/dev/null 2>&1 || status=$?
assert_eq 10 "$status" 'ask notices a tool call followed by text'

test_done
