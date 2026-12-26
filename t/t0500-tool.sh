#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='sib tool, ask -j and bundled tools'

. "$(dirname -- "$0")/test-lib.sh"

sib init >/dev/null 2>&1

tools="$TMPDIR_ROOT/test tools"
mkdir "$tools"
sib config set sib.tools "$tools"
assert_contains "$(env -u PLM_TOOLS sib status)" "Tools:    $tools" \
    "sib.tools configuration sets PLM_TOOLS"
assert_eq "" "$(PLM_TOOLS= sib status | grep Tools: || :)" \
    "an empty PLM_TOOLS overrides sib.tools"

cat >"$RUNTIME/sib-tools-probe" <<'EOF'
#!/usr/bin/env bash
printf '[%s]\n' "$PLM_TOOLS"
EOF
chmod +x "$RUNTIME/sib-tools-probe"

# The backend is another sib, which must not fill it in again. Keep it out
# of the $(...) below: bash 3.2 brace-expands the jq object there.
probe_cmd='cat >/dev/null
    sib tools-probe | jq -Rc "{type: \"message\", role: \"assistant\", content: .}"'
assert_eq "[]" \
    "$(printf q | PLM_TOOLS= SIB_API_CMD=$probe_cmd \
        sib ask -nK -i 4 4>&1 >/dev/null | tail -n 1 | { read -r id; sib show "$id:content"; })" \
    "sib ask keeps an empty PLM_TOOLS for its backend"

expect_fail "sib ask rejects -r with -j" sib ask -r -j

printf 'start' | MOCK_FUNCTION_CALL=1 sib ask -n >/dev/null 2>&1 || :
fc_head=$(sib rev-parse HEAD)

assert_json_eq '{"type":"function_call","call_id":"call_1","name":"f","content":"{}"}' \
    "$(sib tool pending)" \
    "tool pending lists a function_call without output"

assert_eq "" "$(sib tool pending "$(parent_of "$fc_head")")" \
    "tool pending prints nothing when no call is pending"

sib tool pending |
    jq -c '{type: "function_call_output", call_id, content: "result"}' |
    sib ask -j -c >/dev/null

assert_eq "function_call_output" "$(sib show HEAD:type)" \
    "sib ask -j -c chains plm jsonl input as is"

assert_eq "$fc_head" "$(parent_of "$(sib rev-parse HEAD)")" \
    "sib ask -j chains on top of the function_call"

assert_eq "" "$(sib tool pending)" \
    "tool pending ignores calls answered by function_call_output"

status=0
printf '%s\n' \
    '{"type":"function_call_output","call_id":"call_9","content":"a"}' \
    '{"type":"function_call_output","call_id":"call_8","content":"b"}' |
    sib ask -j >/dev/null 2>&1 || status=$?
assert_eq "0" "$status" "sib ask -j sends after chaining several items"

status=0
printf '%s\n' '{"type":"function_call_output","call_id":"call_7"}' |
    sib ask -j -c >/dev/null 2>&1 || status=$?
assert_eq "0" "$status" "sib ask -j -c accepts an item without content"
sib switch HEAD~ 2>/dev/null

assert_eq $'call_9\ncall_8\nmock assistant' \
    "$(sib rev-jsonl HEAD | tail -n 3 | jq -r '.call_id // .content')" \
    "sib ask -j keeps input order and appends the response"

cat >"$tools/echo_args" <<'EOF'
#!/usr/bin/env bash
printf 'got:'; cat; echo err >&2; exit 3
EOF
chmod +x "$tools/echo_args"

expect_input_fail "an empty PLM_TOOLS prevents tool execution" \
    '{"type":"function_call","call_id":"c1","name":"echo_args","content":"{}"}' \
    env PLM_TOOLS= sib tool run

assert_json_eq \
    '{"type":"function_call_output","call_id":"c1","content":"got:{\"a\":1}err"}' \
    "$(printf '%s\n' '{"type":"function_call","call_id":"c1","name":"echo_args","content":"{\"a\":1}"}' |
        sib tool run)" \
    "tool run passes arguments on stdin and captures stdout and stderr"

assert_eq $'c1\nc2' \
    "$(printf '%s\n' \
        '{"type":"function_call","call_id":"c1","name":"echo_args","content":"{}"}' \
        '{"type":"function_call","call_id":"c2","name":"echo_args","content":"{}"}' |
        sib tool run | jq -r .call_id)" \
    "tool run answers every call in order"

cat >"$tools/big" <<'EOF'
#!/usr/bin/env bash
printf '%0200000d' 0
EOF
chmod +x "$tools/big"
assert_eq "200000" \
    "$(printf '%s\n' '{"type":"function_call","call_id":"c1","name":"big","content":"{}"}' |
        sib tool run | jq '.content | length')" \
    "tool run keeps an output larger than an argument can be"

cat >"$tools/leave" <<'EOF'
#!/usr/bin/env bash
sleep 10 &
echo $!
EOF
chmod +x "$tools/leave"
left=$(printf '%s\n' '{"type":"function_call","call_id":"c1","name":"leave","content":"{}"}' |
    sib tool run | jq -r .content)
# It is still there only if tool run did not wait for it
assert_eq "alive" "$(kill "$left" 2>/dev/null && echo alive)" \
    "tool run does not wait for a process the tool left behind"

expect_input_fail \
    "tool run fails on an unknown tool" \
    '{"type":"function_call","call_id":"c1","name":"nope","content":"{}"}' \
    sib tool run

expect_input_fail \
    "tool run rejects a tool name with a path" \
    '{"type":"function_call","call_id":"c1","name":"../tools/echo_args","content":"{}"}' \
    sib tool run

assert_eq "" \
    "$(printf '%s\n' \
        '{"type":"function_call","call_id":"c1","name":"echo_args","content":"{}"}' \
        '{"type":"function_call","call_id":"c2","name":"nope","content":"{}"}' |
        sib tool run 2>/dev/null || :)" \
    "tool run runs nothing when any call fails"

assert_eq "" "$(sib tool run </dev/null)" \
    "tool run prints nothing for no calls"

sib config unset sib.tools
mkdir -p "$SIB_DIR/tools"
printf '[]' >"$SIB_DIR/tools/tools.json"
assert_eq "" "$(env -u PLM_TOOLS sib status | grep Tools: || :)" \
    "sib does not use a tools.json that is not configured"
rm -f "$SIB_DIR/tools/tools.json"
sib config set sib.tools "$tools"

# Run the bundled bash tool, but let the nested sib use the store's tools.
sib config set vendor.other.endpoint https://other.invalid
sib config set vendor.other.model alternate
sib config set vendor.other.apiCmd 'sib plm anthropic'
cat >"$RUNTIME/sib-vendor-probe" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$SIB_VENDOR" "$PLM_ENDPOINT" "$PLM_MODEL" "$SIB_API_CMD" "$PLM_HEADER_CMD" "$PLM_TOOLS"
EOF
chmod +x "$RUNTIME/sib-vendor-probe"
call=$(jq -nc '{type:"function_call", call_id:"c", name:"bash",
    content:({command:"echo $SIB_VENDOR; SIB_VENDOR=other sib vendor-probe"} | tojson)}')
assert_eq "$(printf '%s\n' openai other https://other.invalid alternate 'sib plm anthropic' '' "$tools")" \
    "$(SIB_VENDOR=openai PLM_HEADER_CMD='echo parent' PLM_TOOLS="$RUNTIME/tools" \
        sib tool run <<<"$call" | jq -r .content)" \
    "sib inside a tool resolves its own vendor settings and tools"

bash_tool=$SOURCE_DIR/tools/bash
assert_eq "ok" \
    "$(printf '%s' '{"command":"echo ok"}' | "$bash_tool")" \
    "bash tool runs the command"

if command -v timeout >/dev/null; then
    assert_eq "ok" \
        "$(printf '%s' '{"command":"echo ok","timeout":10}' | "$bash_tool")" \
        "bash tool runs a command within its timeout"
else
    pass "bash tool runs a command within its timeout # SKIP no timeout(1)"
fi

# Only what the tool needs, so no timeout(1)
mkdir "$TMPDIR_ROOT/notimeout"
for c in bash cat jq; do
    ln -s "$(command -v "$c")" "$TMPDIR_ROOT/notimeout/"
done
status=0
out=$(printf '%s' '{"command":"echo ok","timeout":10}' |
    PATH=$TMPDIR_ROOT/notimeout "$bash_tool") || status=$?
assert_eq "1:timeout(1) is not available here; run again without a timeout" "$status:$out" \
    "bash tool asks to retry without timeout(1)"

status=0
out=$(printf '%s' '{"command":"echo out; exit 3"}' | "$bash_tool") || status=$?
assert_eq "3" "$status" "bash tool keeps the exit status"
assert_eq $'out\n\n[command exited with code 3]' "$out" \
    "bash tool reports a non-zero exit status"

expect_fail "bash tool rejects a non-numeric timeout" \
    sh -c "printf '%s' '{\"command\":\"true\",\"timeout\":\"5\"}' | '$bash_tool'"

status=0
ask_out=$(printf 'use a tool' | MOCK_FUNCTION_CALL_ONCE="$TMPDIR_ROOT/fc-once" sib ask -n -i 4 4>"$TMPDIR_ROOT/ids" 2>/dev/null) ||
    status=$?
assert_eq "0" "$status" "sib ask runs the tool and asks again"
assert_eq "$(sib rev-list HEAD~3..HEAD)" "$(<"$TMPDIR_ROOT/ids")" \
    "sib ask -i reports the call, tool output and final response in order"

assert_contains "$ask_out" "function_call_output: got:{}err" \
    "sib ask shows the tool output"

assert_eq $'message\nfunction_call\nfunction_call_output\nmessage' \
    "$(sib rev-jsonl HEAD | jq -r .type)" \
    "sib ask chains call, tool output and the final message"

assert_eq "got:{}err" "$(sib rev-jsonl HEAD | jq -rs '.[2].content')" \
    "sib ask stores the tool output"

printf '%s\n' '{"type":"function_call","call_id":"call_old","name":"echo_args","content":"{}"}' |
    sib ask -n -j -c >/dev/null
printf 'go' | MOCK_FUNCTION_CALL_ONCE="$TMPDIR_ROOT/fc-old" sib ask >/dev/null 2>&1
assert_eq "call_once" \
    "$(sib rev-jsonl HEAD | jq -r 'select(.type == "function_call_output") | .call_id')" \
    "sib ask runs only the calls of the latest response"

assert_json_eq '{"type":"function_call_output","call_id":"c","content":"cancelled"}' \
    "$(echo '{"type":"function_call","call_id":"c","name":"x","content":"{}"}' | sib tool answer cancelled)" \
    "tool answer gives a call the output given"
expect_input_fail "tool answer rejects what is not a call" '{"type":"message","content":"x"}' \
    sib tool answer x

# A tool moves HEAD away, as another sib ask would
cat >"$tools/move_head" <<'EOF'
#!/usr/bin/env bash
sib update-ref HEAD "$OTHER_CHAIN"
EOF
chmod +x "$tools/move_head"
other=$(printf '%s\n' '{"type":"message","role":"user","content":"other"}' | sib chain-jsonl)
status=0
err=$(printf 'use a tool' |
    OTHER_CHAIN=$other MOCK_FC_NAME=move_head MOCK_FUNCTION_CALL_ONCE="$TMPDIR_ROOT/fc-moved" \
        sib ask -n 2>&1 >/dev/null) || status=$?
assert_eq "1" "$status" "sib ask stops when a tool moves HEAD"

assert_eq "$other" "$(sib rev-parse HEAD)" \
    "sib ask does not take HEAD back from the tool that moved it"

tip=$(sed -n 's/^fatal: HEAD was moved by someone else; this chain is at //p' <<<"$err")
assert_eq $'message\nfunction_call\nfunction_call_output' \
    "$(sib rev-jsonl "$tip" | jq -r .type)" \
    "sib ask chains the tool output on its call even if HEAD moved"

# An unterminated OSC would eat the terminal output after it
cat >"$tools/osc" <<'EOF'
#!/usr/bin/env bash
printf 'x\033]99;\ty\177'
EOF
chmod +x "$tools/osc"
ask_out=$(printf 'use a tool' |
    MOCK_FC_NAME=osc MOCK_FUNCTION_CALL_ONCE="$TMPDIR_ROOT/fc-osc" sib ask -n 2>/dev/null)
assert_contains "$ask_out" 'function_call_output: x^[]99; y^?' \
    "sib ask shows control characters of the tool output in caret notation"

assert_eq $'x\033]99;\ty\177' \
    "$(sib rev-jsonl HEAD | jq -j 'select(.type == "function_call_output") | .content')" \
    "sib ask stores the tool output with its control characters"

rm -f "$TMPDIR_ROOT/fc-closed"
printf 'use a tool' |
    run_closed_stdout env MOCK_FUNCTION_CALL_ONCE="$TMPDIR_ROOT/fc-closed" \
        sib ask -n 2>/dev/null || :
assert_eq "got:{}err" \
    "$(sib rev-jsonl HEAD | jq -r 'select(.type == "function_call_output") | .content')" \
    "sib ask keeps the tool output when nobody reads stdout"

test_done
