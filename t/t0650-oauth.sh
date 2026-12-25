#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='sib oauth login, headers and refresh with a fake curl'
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

expect_fail 'Claude login does not sign in to Codex' sib oauth codex
callback=http://localhost:1455/auth/callback
expect_fail 'rejects wrong Codex state' sib oauth codex login <<<"$callback?code=test&state=wrong"

# Read the real state from the prompt without starting a browser.
export PAYLOAD
PAYLOAD=$(printf '%s' '{"https://api.openai.com/auth":{"chatgpt_account_id":"acct-1"}}' |
    openssl base64 -A | tr '+/' '-_' | tr -d '=')
cat >"$RUNTIME/curl" <<'EOF'
#!/usr/bin/env bash
[[ ${!#} == https://auth.openai.com/oauth/token ]] || exit 1
[[ $* == *application/x-www-form-urlencoded* ]] || exit 1
body=$(cat)
case $body in
    grant_type=authorization_code*'&code=a%2Bb&'*'&code_verifier='?*) prefix=first ;;
    grant_type=refresh_token*'&refresh_token=r%2B1') prefix=second ;;
    *) exit 1 ;;
esac
printf '{"access_token":"%s.%s.sig","refresh_token":"r+1","expires_in":3600}' "$prefix" "$PAYLOAD"
EOF
# Two fifos rather than coproc, which bash 3.2 lacks. Opening them
# read-write does not wait for the other end.
mkfifo "$TMPDIR_ROOT/answer" "$TMPDIR_ROOT/prompt"
exec 7<>"$TMPDIR_ROOT/answer" 8<>"$TMPDIR_ROOT/prompt"
sib oauth codex login <&7 >&8 2>&1 &
pid=$!
state=
while IFS= read -r -t 5 line <&8; do
    if [[ $line == https://auth.openai.com/oauth/authorize\?* ]]; then
        state=${line#*&state=}
        state=${state%%&*}
        break
    fi
done
[[ -n $state ]] || { kill "$pid" || :; fail 'no Codex authorization URL'; }
echo "$callback?code=a%2Bb&scope=openid&state=$state" >&7
wait "$pid" || fail 'Codex login'
exec 7>&- 8>&-
codex="Authorization: Bearer first.$PAYLOAD.sig
chatgpt-account-id: acct-1
originator: sib
OpenAI-Beta: responses=experimental
Accept: text/event-stream"
assert_eq "$codex" "$(sib oauth codex)" 'prints Codex headers with the account from the access token'
file=$SIB_DIR/auth/codex.json
printf '%s\n' '{"access":"old","refresh":"r+1","expires":0}' >"$file"
assert_eq "${codex/first/second}" "$(sib oauth codex)" 'refreshes Codex with a form-encoded grant'
assert_eq "${headers/first/second}" "$(sib oauth claude)" 'keeps Claude credentials separate'

test_done
