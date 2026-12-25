#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='sibwebd in Firefox, in a container (needs go and docker)

Firefox drops a connection that is silent for 5 seconds after the network
changes, even one to localhost, and a page that reads it with fetch() gets
"TypeError: Error in input stream". A job is silent while a tool runs.'
. "$(dirname "$0")/test-lib.sh"

[[ ${SIB_TEST_DOCKER:-} = true ]] || test_skip 'SIB_TEST_DOCKER is not true'
docker info >/dev/null 2>&1 || fail 'no docker'

# Static, to run on the libc of the image
(cd "$SOURCE_DIR/webd" && CGO_ENABLED=0 go build -buildvcs=false -o "$RUNTIME/sibwebd" .) ||
    fail 'builds'

# The network of the host, as one for the build would change it, and so
# trip the browser of whoever runs this
image=sib-test-firefox
docker build --network host -t "$image" - >"$TMPDIR_ROOT/build.log" 2>&1 <<'EOF' || {
FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates firefox-esr git iproute2 jq python3 && rm -rf /var/lib/apt/lists/*
EOF
    tail -n 20 "$TMPDIR_ROOT/build.log" >&2
    fail 'builds the image'
}

cat >"$TMPDIR_ROOT/drive.py" <<'EOF2'
import json, os, re, socket, subprocess, threading, time, urllib.request

tmp = '/tmp/browser'
WEBD, PROXY, SILENT = 8042, 8043, 8044
result = {}

def wait(what, f, seconds=30):
    end = time.time() + seconds
    while time.time() < end:
        v = f()
        if v:
            return v
        time.sleep(0.1)
    raise Exception('timed out: ' + what)

def connect(port):
    def attempt():
        try:
            return socket.create_connection(('127.0.0.1', port))
        except OSError:
            return None
    return wait('port %d' % port, attempt, 60)

def serve(port, handle):
    s = socket.create_server(('127.0.0.1', port))
    def loop():
        while True:
            threading.Thread(target=handle, args=(s.accept()[0],), daemon=True).start()
    threading.Thread(target=loop, daemon=True).start()

def silent(c):
    c.recv(65536)
    c.sendall(b'HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\n'
              b'Content-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n')
    time.sleep(600)

# Between the browser and sibwebd, to count and to cut the streams of jobs
follows = []
def proxy(c):
    up = connect(WEBD)
    def pump(a, b, seen=None):
        try:
            while True:
                data = a.recv(65536)
                if not data:
                    break
                if seen and b'GET /job/' in data:
                    follows.append((c, up, data))
                b.sendall(data)
        except OSError:
            pass
        for s in a, b:
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
    threading.Thread(target=pump, args=(up, c), daemon=True).start()
    pump(c, up, True)

class Marionette:
    def __init__(self):
        self.s = connect(2828)
        self.f = self.s.makefile('rb')
        self.n = 0
        self.read()
        self('WebDriver:NewSession', {})
    def read(self):
        size = b''
        while not size.endswith(b':'):
            c = self.f.read(1)
            if not c:
                raise Exception('the browser is gone')
            size += c
        return json.loads(self.f.read(int(size[:-1])))
    def __call__(self, name, params):
        self.n += 1
        m = json.dumps([0, self.n, name, params]).encode()
        self.s.sendall(b'%d:%s' % (len(m), m))
        _, _, error, value = self.read()
        if error:
            raise Exception(error)
        return value
    def js(self, script):
        return self('WebDriver:ExecuteScript', {'script': script, 'args': []})['value']

subprocess.check_call(['sib', 'init'], stderr=subprocess.DEVNULL)
serve(SILENT, silent)
serve(PROXY, proxy)
children = [subprocess.Popen(['sibwebd', '-l', '127.0.0.1:%d' % WEBD])]
try:
    os.makedirs(tmp + '/home')
    os.makedirs(tmp + '/profile')
    children.append(subprocess.Popen(
        ['firefox-esr', '--headless', '--no-remote', '--marionette', '--profile', tmp + '/profile'],
        env=dict(os.environ, HOME=tmp + '/home'),
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
    m = Marionette()
    connect(WEBD).close()
    url = 'http://127.0.0.1:%d/' % PROXY
    job = urllib.request.urlopen(url, b'question').read().decode()
    m('WebDriver:Navigate', {'url': url + '?job=' + job})
    live = lambda: m.js('return document.querySelector(".live pre")?.textContent ?? ""')
    errors = lambda: m.js('''return [...document.querySelectorAll(".error")]
        .map((e) => e.textContent).join()''')
    wait('the display', live)
    # The browser itself sees a change of the network as it starts
    time.sleep(8)
    m.js('''const set = (s) => { document.documentElement.dataset.control = s; };
        set("reading");
        (async () => {
            const r = (await fetch("http://127.0.0.1:%d/")).body.getReader();
            while (!(await r.read()).done);
        })().then(() => set("done"), (e) => set(String(e)));''' % SILENT)
    control = lambda: m.js('return document.documentElement.dataset.control')
    time.sleep(6)
    result['before'] = control()

    for args in ('link add test0 type dummy', 'addr add 192.0.2.2/24 dev test0',
                 'link set test0 up', 'route add default via 192.0.2.1'):
        subprocess.check_call(['ip'] + args.split())
    try:
        wait('the browser to drop the silent stream', lambda: control() != 'reading', 20)
    except Exception:
        pass
    time.sleep(2)
    result.update(control=control(), live=live(), error=errors(), follows=len(follows))

    if not result['error']:
        for s in follows[0][:2]:
            s.shutdown(socket.SHUT_RDWR)
        wait('the page to connect again', lambda: len(follows) > 1)
        time.sleep(1)
        got = re.search(rb'(?i)last-event-id: *(\S+)', follows[1][2])
        result.update(last=got and got[1].decode(), again=live())
        open(os.environ['GATE'], 'w').close()
        wait('the end of the job', lambda: m.js('return !document.querySelector("form").hidden'))
        answer = 'return document.querySelector(".trace.assistant .text").textContent.trim()'
        result.update(end=m.js(answer), end_error=errors(),
                      title=m.js('return document.title'), address=m.js('return location.search'))
finally:
    for c in reversed(children):
        c.terminate()
    for c in children:
        try:
            c.wait(10)
        except subprocess.TimeoutExpired:
            c.kill()
print(json.dumps(result))
EOF2

# Show something, then nothing until the gate opens, as with a slow tool
hook='printf "early 한글 " >&3; while [ ! -e "$GATE" ]; do sleep 0.1; done'
# With no network but its own, to change as root there. The files go in by
# stdin, as docker may not see ours: in CI the test is in a container too
result=$(tar -C "$TMPDIR_ROOT" -cf - runtime drive.py |
    docker run --rm -i --init --network none --cap-add NET_ADMIN --shm-size 512m \
    -e PATH=/sib/runtime:/usr/sbin:/usr/bin:/sbin:/bin \
    -e LANG=C.UTF-8 -e SIB_DIR=/tmp/store -e GATE=/tmp/gate -e MOCK_SEND_HOOK="$hook" \
    "$image" sh -c 'mkdir /sib && tar -C /sib -xf - && exec python3 /sib/drive.py') ||
    fail 'drives the browser'
get() {
    jq -r --arg key "$1" '.[$key]' <<<"$result"
}

assert_eq reading "$(get before)" 'the browser keeps a silent stream'
assert_eq 'TypeError: Error in input stream' "$(get control)" \
    'but drops it once the network changes'
assert_eq '' "$(get error)" 'a page that follows a silent job gets no error'
assert_eq 'early 한글 ' "$(get live)" 'and still shows the job'
assert_eq 1 "$(get follows)" 'on the same connection'
assert_eq 1 "$(get last)" 'if cut, it connects again from where it was'
assert_eq 'early 한글 ' "$(get again)" 'and shows nothing twice'
assert_eq 'mock assistant' "$(get end)" 'the answer comes in the end'
assert_eq '' "$(get end_error)" 'with no error'
assert_match "$(get address)" '^\?r=[0-9a-f]{40}$' 'and the address is that of the chain'
address=$(get address)
assert_eq "${address:3:8} question" "$(get title)" 'as is the hash in the title'

test_done
