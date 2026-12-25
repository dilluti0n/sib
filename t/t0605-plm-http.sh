#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='plm-http status and header handling with a fake curl'
. "$(dirname "$0")/test-lib.sh"

export FIX=$TMPDIR_ROOT PLM_ENDPOINT=http://fake.invalid
cat >"$RUNTIME/curl" <<'EOF'
#!/usr/bin/env bash
while (($#)); do
    [[ $1 != -H ]] || cat "${2#@}" >"$FIX/headers"
    shift
done
cat >"$FIX/request"
cat "$FIX/response"
EOF
chmod +x "$RUNTIME/curl"

printf 'HTTP/1.1 100 Continue\r\n\r\nHTTP/2 200\r\ncontent-type: text/event-stream; charset=utf-8\r\n\r\ndata: x\n' \
    >"$FIX/response"
assert_eq 'data: x' "$(plm-http -D "$FIX/dump" </dev/null)" 'prints only the body'
assert_eq $'HTTP/2 200\ncontent-type: text/event-stream; charset=utf-8' "$(<"$FIX/dump")" \
    '-D writes the headers of the final response, after 1xx'

printf 'HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/html\r\n\r\n<h1>bad gateway</h1>\n' \
    >"$FIX/response"
status=0
out=$(plm-http </dev/null 2>"$FIX/err") || status=$?
assert_eq '1:' "$status:$out" 'fails with nothing on stdout on a non-2xx status'
assert_contains "$(<"$FIX/err")" 'HTTP 502' 'reports the status'
assert_contains "$(<"$FIX/err")" '<h1>bad gateway</h1>' 'reports a body that is not JSON'

printf 'HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n<p>login</p>\n' >"$FIX/response"
expect_fail 'refuses an unexpected media type' plm-http </dev/null
assert_contains "$(plm-http </dev/null 2>&1)" '<p>login</p>' \
    'reports the body of an unexpected media type'

stream=$'event: response.created\r\ndata: {"type":"response.created"}\r\n\r\n'
printf 'HTTP/2 200\r\n\r\n%s' "$stream" >"$FIX/response"
plm-http -D "$FIX/dump" </dev/null >"$FIX/body"
cmp <(printf %s "$stream") "$FIX/body" || fail 'changed the response body'
pass 'preserves a Codex stream without Content-Type'
assert_eq 'HTTP/2 200' "$(<"$FIX/dump")" 'does not invent a Content-Type in the header dump'
printf 'HTTP/2 200\r\n\r\ndata: x\n' >"$FIX/response"
assert_eq 'data: x' "$(plm-http </dev/null)" 'accepts a stream starting with data'
printf 'HTTP/2 200\r\n\r\n<html>login</html>\n' >"$FIX/response"
expect_fail 'rejects untyped HTML' plm-http </dev/null
assert_contains "$(plm-http </dev/null 2>&1)" '<html>login</html>' 'reports the inspected line on failure'
printf 'HTTP/2 200\r\nContent-Type: text/html\r\n\r\n%s' "$stream" >"$FIX/response"
expect_fail 'never overrides an explicit media type' plm-http </dev/null

: >"$FIX/response"
assert_contains "$(plm-http </dev/null 2>&1)" 'no HTTP response' 'notices a missing response'

printf 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{}\n' >"$FIX/response"
# The header command neither shows in argv nor reads the request
PLM_HEADER_CMD='cat >/dev/null; ps -o args= -p $$ >"$FIX/argv"; echo "x-api-key: s3cr3t"' \
    plm-http -H 'v: 1' <<<'{"req":1}' >/dev/null
assert_eq $'Content-Type: application/json\nv: 1\nx-api-key: s3cr3t' "$(<"$FIX/headers")" \
    'sends extra headers, then the auth headers'
assert_eq '{"req":1}' "$(<"$FIX/request")" 'the header command does not read the request'
assert_not_contains "$(<"$FIX/argv")" s3cr3t 'the header command is not in argv'

test_done
