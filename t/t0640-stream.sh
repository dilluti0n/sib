#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='Streaming through real curl from a local SSE server'
. "$(dirname "$0")/test-lib.sh"

command -v python3 >/dev/null || test_skip_or_die SIB_TEST_PYTHON 'no python3'

sib init >/dev/null 2>&1
cp "$SOURCE_DIR/plm-anthropic" "$SOURCE_DIR/plm-send" "$SOURCE_DIR/plm-wrap" "$RUNTIME/"
export PLM_HEADER_CMD="echo x-api-key: fake" PLM_MODEL=m PLM_TOOLS="$SOURCE_DIR/tools"
GATE=$TMPDIR_ROOT/gate

# Each path is a scenario. Gated ones send a first delta and hold the
# rest until $GATE exists, so the client can only see the first delta
# early if nothing on its way buffers it.
cat >"$TMPDIR_ROOT/server.py" <<'EOF'
import json, os, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

gate = sys.argv[1]

# Quit with the test script, which holds the other end of stdin
threading.Thread(target=lambda: (sys.stdin.read(), os._exit(0)), daemon=True).start()

def wait_gate():
    for _ in range(200):
        if os.path.exists(gate):
            return
        time.sleep(0.05)

def ant(t, **kw):
    return 'event: %s\ndata: %s\n\n' % (t, json.dumps(dict(type=t, **kw)))

def oai(t, **kw):
    return ant(t, **kw)

def text_block(i, *parts):
    yield ant('content_block_start', index=i, content_block={'type': 'text', 'text': ''})
    for p in parts:
        yield p if callable(p) else ant('content_block_delta', index=i,
                                        delta={'type': 'text_delta', 'text': p})
    yield ant('content_block_stop', index=i)

def ant_gate():
    yield ant('message_start', message={'model': 'm'})
    yield from text_block(0, 'first', wait_gate, ' rest')
    yield ant('message_delta', delta={'stop_reason': 'end_turn'})
    yield ant('message_stop')

def ant_long():
    yield ant('message_start', message={'model': 'm'})
    yield from text_block(0, *['%0100d' % i for i in range(2000)])
    yield ant('message_delta', delta={'stop_reason': 'end_turn'})
    yield ant('message_stop')

def tool_start():
    yield ant('message_start', message={'model': 'm'})
    yield ant('content_block_start', index=0, content_block={
        'type': 'tool_use', 'id': 'c1', 'name': 'bash', 'input': {}})
    yield ant('content_block_delta', index=0,
              delta={'type': 'input_json_delta', 'partial_json': '{"command":"touch ran"'})

def ant_cut():
    yield from tool_start()

def ant_badjson():
    yield from tool_start()
    yield ant('content_block_stop', index=0)
    yield ant('message_delta', delta={'stop_reason': 'tool_use'})
    yield ant('message_stop')

def oai_gate():
    msg = {'type': 'message', 'role': 'assistant',
           'content': [{'type': 'output_text', 'text': 'first rest'}]}
    yield oai('response.created')
    yield oai('response.output_text.delta', delta='first')
    yield wait_gate
    yield oai('response.output_text.delta', delta=' rest')
    yield oai('response.output_text.done')
    yield oai('response.output_item.done', item=msg)
    yield oai('response.completed', response={'id': 'r1', 'output': [msg]})

scenarios = {'/ant/gate': ant_gate, '/ant/long': ant_long, '/ant/cut': ant_cut,
             '/ant/badjson': ant_badjson, '/oai/gate': oai_gate}

class H(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.0'
    def log_message(self, *a):
        pass
    def do_POST(self):
        self.rfile.read(int(self.headers['Content-Length']))
        if self.path == '/429':
            self.send_response(429)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(b'{"error":"slow down"}')
            return
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        try:
            for e in scenarios[self.path]():
                if callable(e):
                    e()
                else:
                    self.wfile.write(e.encode())
                    self.wfile.flush()
        except BrokenPipeError:
            pass

s = ThreadingHTTPServer(('127.0.0.1', 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
EOF

# No coproc in bash 3.2. fd 8 holds the server's stdin until we exit.
mkfifo "$TMPDIR_ROOT/srv.in" "$TMPDIR_ROOT/srv.out"
python3 "$TMPDIR_ROOT/server.py" "$GATE" <"$TMPDIR_ROOT/srv.in" >"$TMPDIR_ROOT/srv.out" &
exec 8>"$TMPDIR_ROOT/srv.in"
read -r port <"$TMPDIR_ROOT/srv.out"
URL=http://127.0.0.1:$port

# Wait until $1 contains $2, for up to 5s
wait_for() {
    local i
    for ((i = 0; i < 100; i++)); do
        [[ $(cat "$1" 2>/dev/null) != *"$2"* ]] || return 0
        sleep 0.05
    done
    return 1
}

# Run sib plm $1 against a gated scenario and check that the first delta
# is displayed while the server still holds the rest.
gated() {
    local vendor=$1 path=$2 display=$TMPDIR_ROOT/display.$1 out=$TMPDIR_ROOT/out.$1 pid
    rm -f "$GATE"
    sib rev-jsonl HEAD | PLM_ENDPOINT=$URL$path sib plm "$vendor" >"$out" 3>"$display" &
    pid=$!
    if wait_for "$display" first; then
        early=yes
    else
        early=no
    fi
    assert_eq 'yes:' "$early:$(jq -r .content "$out" 2>/dev/null)" \
        "$vendor: first delta shows before the stream ends"
    touch "$GATE"
    wait "$pid" || fail "$vendor: stream completes after the gate opens"
    assert_eq 'first rest' "$(jq -r .content "$out")" "$vendor: whole response is kept"
}

sib chain-jsonl <<<'{"role":"user","content":"hi"}' | xargs sib update-ref HEAD
gated anthropic /ant/gate
gated openai /oai/gate

# With --retry, curl -i prints every response in one stream, and the
# status of the first one would decide.
status=0
err=$(PLM_ENDPOINT=$URL/429 plm-http 2>&1 <<<'{}') || status=$?
assert_eq "1:HTTP 429 from $URL/429"$'\n''{"error":"slow down"}' "$status:$err" \
    'a rate limit is reported once, without a retry'

# Display goes to sib ask's stdout. A reader gone after one byte must not
# lose a response larger than the pipe buffer.
sib config set sib.vendor anthropic
sib config set vendor.anthropic.apiCmd 'sib plm anthropic'
sib config set vendor.anthropic.endpoint "$URL/ant/long"
parent=$(sib rev-parse HEAD)
status=0
echo more | sib ask -K -i 4 4>"$TMPDIR_ROOT/ids" | head -c 1 >/dev/null || status=$?
assert_eq 0 "$status" 'ask succeeds when the display reader goes away'
new=$(tail -n 1 "$TMPDIR_ROOT/ids")
assert_eq 200000 "$(sib show "$new:content" | wc -c | tr -d ' ')" \
    'ask stores the whole response anyway'
assert_eq "$parent" "$(sib rev-parse HEAD)" 'HEAD stays with -K'

# A tool call cut short must neither be chained nor run.
cd "$TMPDIR_ROOT"
for path in cut badjson; do
    sib config set vendor.anthropic.endpoint "$URL/ant/$path"
    : >"$TMPDIR_ROOT/ids"
    status=0
    echo go | sib ask -K -i 4 4>"$TMPDIR_ROOT/ids" >/dev/null 2>&1 || status=$?
    assert_eq '1:0' "$status:$(wc -l <"$TMPDIR_ROOT/ids" | tr -d ' ')" \
        "$path tool input: ask fails after chaining only the user turn"
    [[ ! -e $TMPDIR_ROOT/ran ]] || fail "$path tool input: nothing runs"
    pass "$path tool input: nothing runs"
done

test_done
