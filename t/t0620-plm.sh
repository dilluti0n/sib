#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='sib plm and per-vendor API backends'
. "$(dirname "$0")/test-lib.sh"

sib init >/dev/null 2>&1
printf 'question' | sib ask -c
before=$(head_hash)
items=$(sib rev-jsonl HEAD | sib plm openai 3>"$TMPDIR_ROOT/display")
assert_eq 'mock assistant' "$(jq -r .content <<<"$items")" \
    'sib plm openai prints only the response traces'
assert_eq 'mock assistant' "$(<"$TMPDIR_ROOT/display")" 'sib plm openai displays on fd 3'
assert_eq "$before" "$(head_hash)" 'sib plm openai leaves HEAD alone'
expect_fail 'sib plm rejects an unknown backend' sib plm unknown

cat >"$RUNTIME/test-backend" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >&3
jq -sc '{role:"assistant", content: (.[-1].content + "!")}'
EOF
chmod +x "$RUNTIME/test-backend"

sib config set vendor.openai.apiCmd 'test-backend "live display"'
assert_eq 'live display' "$(sib ask -r)" 'ask runs the configured command with arguments'
assert_eq 'question!' "$(sib show HEAD:content)" 'ask passes the chain as JSONL and appends the response'
assert_eq 'mock assistant' "$(SIB_API_CMD='sib plm openai' sib ask -Kr)" \
    'SIB_API_CMD overrides the configured command'

before=$(head_hash)
sib config set vendor.openai.apiCmd 'test-backend partial; exit 1'
expect_fail 'ask rejects partial output from a failed backend' sib ask -r
assert_eq "$before" "$(head_hash)" 'a failed backend leaves HEAD alone'

sib config set sib.vendor other
expect_fail 'ask fails without an API command' sib ask -r
assert_contains "$(sib ask -r 2>&1 || :)" 'set vendor.other.apiCmd' \
    'ask names the missing API command'
assert_contains "$(SIB_API_CMD='' sib status)" \
    $'Endpoint: (not set)\nModel:    (not set)\nAPI cmd:  (not set)' \
    'status shows what is not set'
printf 'later' | sib ask -c
assert_eq later "$(sib show HEAD:content)" 'ask -c needs no API command'

sib config unset sib.vendor
assert_contains "$(sib ask -r 2>&1 || :)" 'set sib.vendor' 'ask reports a missing vendor'

test_done
