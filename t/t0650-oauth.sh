#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='sib oauth claude login, headers and refresh with a fake curl'
. "$(dirname "$0")/test-lib.sh"

sib init >/dev/null 2>&1
export CLAUDE_CODE_VERSION=1.2.3
cat >"$RUNTIME/curl" <<'EOF'
#!/usr/bin/env bash
jq -ce '
    if .grant_type == "authorization_code" and .code == "code" then
        {access_token:"first",refresh_token:"keep",expires_in:3600}
    elif .grant_type == "refresh_token" and .refresh_token == "keep" then
        {access_token:"second",expires_in:3600}
    else error("unexpected grant") end'
EOF
chmod +x "$RUNTIME/curl"

expect_fail 'requires login' sib oauth claude
expect_fail 'checks returned state' sib oauth claude login <<<'code#wrong'
assert_eq '' "$(sib oauth claude login <<<'code' 2>/dev/null)" 'login keeps stdout clean'
headers='Authorization: Bearer first
anthropic-beta: claude-code-20250219,oauth-2025-04-20
user-agent: claude-cli/1.2.3
x-app: cli'
assert_eq "$headers" "$(sib oauth claude)" 'prints all Claude request headers'

file=$SIB_DIR/auth/claude.json
printf '%s\n' '{"access":"old","refresh":"keep","expires":0}' >"$file"
assert_eq "${headers/first/second}" "$(sib oauth claude)" 'refreshes expired sib-claude credentials'
assert_eq keep "$(jq -r .refresh "$file")" 'retains the refresh token when not rotated'

test_done
