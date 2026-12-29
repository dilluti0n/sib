#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='Requests that the real Anthropic API accepts (needs network)

Set SIB_TEST_API_LIVE=true to run it. It authenticates with the headerCmd of
SIB_VENDOR, or of sib.vendor, in your own store. Requests go to the token
counting endpoint, which checks them like a real one but is free.'

# test-lib.sh replaces these
user_store=${SIB_DIR:-$HOME/.sib} user_vendor=${SIB_VENDOR:-} user_path=$PATH
. "$(dirname "$0")/test-lib.sh"

[[ ${SIB_TEST_API_LIVE:-} = true ]] ||
    test_skip_or_die SIB_TEST_API_LIVE 'SIB_TEST_API_LIVE is not true'

user_config() {
    git --git-dir="$user_store" config --get "$1"
}
: "${user_vendor:=$(user_config sib.vendor || :)}"
[[ $(user_config "vendor.$user_vendor.endpoint" || :) == https://api.anthropic.com/* ]] ||
    test_skip_or_die SIB_TEST_API_LIVE "vendor '$user_vendor' is not Anthropic; set SIB_VENDOR"
header_cmd=$(user_config "vendor.$user_vendor.headerCmd") ||
    test_skip_or_die SIB_TEST_API_LIVE "vendor '$user_vendor' has no headerCmd"
# Run it once, with the sib and the store it was written for
API_HEADERS=$(PATH=$user_path SIB_DIR=$user_store sh <<<"$header_cmd") && [[ -n $API_HEADERS ]] ||
    test_skip_or_die SIB_TEST_API_LIVE "headerCmd of vendor '$user_vendor' failed"
export API_HEADERS PLM_HEADER_CMD='printf "%s\n" "$API_HEADERS"'

sib init >/dev/null 2>&1
cp "$SOURCE_DIR/plm-anthropic" "$RUNTIME/"
export PLM_ENDPOINT=https://api.anthropic.com/v1/messages/count_tokens
export PLM_MODEL=claude-opus-5-6 PLM_TOOLS=$SOURCE_DIR/tools PLM_THINKING='{"type":"adaptive"}'

# Send what plm-anthropic built, less the fields that counting does not
# take, and answer with a reply once the API has accepted it.
mv "$RUNTIME/plm-http" "$RUNTIME/plm-http-real"
cat >"$RUNTIME/plm-http" <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
jq -c 'del(.max_tokens, .stream)' | plm-http-real "$@" | jq -e .input_tokens >/dev/null
echo '{"model":"m","stop_reason":"end_turn","content":[{"type":"text","text":"ok"}]}'
EOS
chmod +x "$RUNTIME/plm-http"

msg() {
    jq -nc --arg role "$1" --arg content "$2" '{type: "message", $role, $content}'
}
call() {
    jq -nc --arg call_id "$1" '{type: "function_call", $call_id, name: "bash", content: "{\"command\":\"true\"}"}'
}
output() {
    jq -nc --arg call_id "$1" --arg content "$2" '{type: "function_call_output", $call_id, $content}'
}
send() {
    sib plm anthropic 2>&1 >/dev/null 3>/dev/null
}
accepts() {
    local err
    err=$(send) || { printf '%s\n' "$err" >&2; fail "$1"; }
    pass "$1"
}

accepts 'a question' < <(msg user hi)
# Without this, an endpoint that stopped checking would pass everything
err=$({ msg user hi; call c; msg user hi; } | send) && fail 'the endpoint checks requests'
assert_contains "$err" 'invalid_request_error' 'the endpoint checks requests'

accepts 'leading system messages' < <(
    msg system s1; msg developer s2; msg user hi)
accepts 'a system message after a reply' < <(
    msg user hi; msg assistant yo; msg system s; msg user hi)
accepts 'a system message within a user turn' < <(
    msg user hi; msg system s; msg user hi; msg assistant yo; msg user hi)
accepts 'a system message between a tool call and its output' < <(
    msg user hi; call c; msg system s; output c ok)

accepts 'an empty reply' < <(
    msg user hi; msg assistant ''; msg user hi)
accepts 'blank messages of every role' < <(
    msg system ' '; msg user hi; msg assistant $'\n\n'; msg user $'\t'; msg user hi)
accepts 'an empty reply after a system message' < <(
    msg user hi; msg assistant yo; msg system s; msg assistant ''; msg user hi)

accepts 'an empty tool output' < <(
    msg user hi; call c; output c '')
accepts 'parallel tool calls' < <(
    msg user hi; call c; call d; output c ok; output d ok)
accepts 'tool ids of other vendors' < <(
    msg user hi; call 'call_a|fc_b'; output 'call_a|fc_b' ok)
# plm-anthropic does not cut ids; this fails if the API starts to limit them
long=call_$(printf '%0251d' 0)
accepts 'a tool id of 256 characters' < <(
    msg user hi; call "$long"; output "$long" ok)
accepts 'reasoning of other vendors' < <(
    msg user hi; echo '{"type":"reasoning","summary":"why","encrypted_content":"x"}'
    msg assistant yo; msg user hi)

test_done
