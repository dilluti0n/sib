#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='Rules of the real Anthropic API that plm-anthropic works around (needs network)

Requests go to the API as they are, not through plm-anthropic. A failure
means that the API has changed: a rule that is gone may leave code in
plm-anthropic without a use, and a new one may need some.

Set SIB_TEST_API_LIVE=true to run it. It authenticates with the headerCmd of
SIB_VENDOR, or of sib.vendor, in your own store. Requests go to the token
counting endpoint, which checks them like a real one but is free.'

. "$(dirname "$0")/lib-anthropic-live.sh"

# Send the request that the jq program <filter> makes, with $x set to <x>
send() {
    jq -nc --arg model "$PLM_MODEL" --arg x "$2" '
        def text($s): {type: "text", text: $s};
        def msg($role; $s): {role: $role, content: [text($s)]};
        def tool($id): {tools: [{name: "f", input_schema: {type: "object"}}], messages: [
            msg("user"; "u"),
            {role: "assistant", content: [{type: "tool_use", id: $id, name: "f", input: {}}]},
            {role: "user", content: [{type: "tool_result", tool_use_id: $id, content: "ok"}]}]};
        {model: $model} + '"$1" | plm-http -H 'anthropic-version: 2023-06-01' 2>&1
}
accepts() {
    local res
    res=$(send "$2" "${3:-}") && jq -e .input_tokens >/dev/null 2>&1 <<<"$res" ||
        { printf '%s\n' "$res" >&2; fail "accepts $1"; }
    pass "accepts $1"
}
# The error must be the expected one, not that of a bad key or model
refuses() {
    local res
    res=$(send "$3" "${4:-}") &&
        { printf '%s\n' "$res" >&2; fail "refuses $1"; }
    assert_contains "$res" "$2" "refuses $1"
}

user='{messages: [msg("user"; $x)]}'
assistant='{messages: [msg("user"; "u"), msg("assistant"; $x), msg("user"; "u")]}'
system='{system: [text($x)], messages: [msg("user"; "u")]}'
later_system='{messages: [msg("user"; "u"), msg("system"; $x)]}'
beside='{messages: [{role: "user", content: [text($x), text("u")]}]}'

# Blank messages are left out
for where in user assistant system later_system beside; do
    accepts "text: $where" "${!where}" x
done
for where in user assistant system beside; do
    refuses "empty text: $where" 'must be non-empty' "${!where}" ''
done
refuses 'empty text: later_system' 'must contain non-whitespace text' "$later_system" ''
for where in user assistant system later_system; do
    refuses "whitespace: $where" 'must contain non-whitespace text' "${!where}" $' \n\t'
done
accepts 'whitespace: beside' "$beside" $' \n\t'

# A later system message is moved behind the next user turn
refuses 'a system message after a reply' "role 'system' must follow a 'user' message" \
    '{messages: [msg("user"; "u"), msg("assistant"; "a"), msg("system"; "s"), msg("user"; "u")]}'

# Other characters in tool ids are replaced, but ids are not cut
refuses 'other characters in a tool id' "should match pattern '^[a-zA-Z0-9_-]+\$'" \
    'tool($x)' 'call_a|fc_b'
accepts 'a tool id of 256 characters' 'tool($x)' "call_$(printf '%0251d' 0)"

test_done
