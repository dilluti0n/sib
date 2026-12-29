# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only
#
# Sourced in place of test-lib.sh by tests that send requests to the real
# Anthropic API. Skips the test unless SIB_TEST_API_LIVE is true. Sets up
# plm-http for the token counting endpoint, which checks a request like a
# real one but is free, with the headerCmd of SIB_VENDOR, or of sib.vendor,
# in the store of the user.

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
export PLM_ENDPOINT=https://api.anthropic.com/v1/messages/count_tokens
export PLM_MODEL=claude-opus-5-6
