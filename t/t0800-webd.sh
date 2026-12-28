#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='sibwebd, the web viewer (needs go)'
. "$(dirname "$0")/test-lib.sh"

(cd "$SOURCE_DIR/webd" && go build -buildvcs=false -o "$RUNTIME/sibwebd" .) || fail 'builds'
pass 'builds'

sib init 2>/dev/null
tip=$(printf '%s\n' \
    '{"role":"user","content":"a\n<b>"}' \
    '{"type":"reasoning","summary":"why it is longer than the header"}' \
    '{"type":"function_call","name":"f","x:key":"a value longer than the header",'\
'"content":"{\"cmd\":\n<x>}"}' \
    '{"type":"message","role":"assistant","content":"**later** <file> '\
'[x](javascript:alert(1)) 1~2, 3~4\n\n|a|\n|-|\n|b|"}' | sib chain-jsonl)
root=$(sib rev-parse "$tip~3")
call=$(sib rev-parse "$tip~1")
why=$(sib rev-parse "$tip~2")
sib update-ref refs/conv/topic/a "$tip" ''

port=$((20000 + RANDOM % 20000))
url=http://127.0.0.1:$port
sibwebd -l "127.0.0.1:$port" &
webd=$!
# cleanup exits with the status it finds in $?
trap 'status=$?; set +e; kill $webd 2>/dev/null; (exit $status); cleanup' EXIT
curl -s --retry 10 --retry-connrefused --retry-delay 1 -o /dev/null "$url/"

assert_contains "$(curl -sS "$url/")" '<form action="/">' 'the index is a form to start'

# The text of the index, with single spaces
index() {
    curl -sS "$url/" | sed 's/<[^>]*>//g' | tr -s '[:space:]' ' '
}

html=$(curl -sS "$url/?r=$tip")
assert_contains "$html" "id=\"$root\">" 'every trace has an anchor'
assert_contains "$html" "<div class=\"trace user\" id=\"$root\">" 'marks who wrote a message'
text=$(sed 's/<[^>]*>//g' <<<"$html")
assert_contains "$text" $'\na\n&lt;b&gt;\n'"user ${root:0:12}" 'shows a message, then its metadata'
assert_contains "$text" "f function_call a value ... ${call:0:12}" 'cuts a long value'
assert_contains "$html" '<span class="preview">{&#34;cmd&#34;: &lt;x&gt;}</span>' \
    'lists a step in one line'
assert_contains "$text" $'why it is longer than the header\n'"reasoning ${why:0:12}" \
    'shows a summary as text if there is no content'
assert_contains "$html" '<strong>later</strong> &lt;file&gt;' \
    'renders an answer, but not HTML in it'
assert_contains "$html" '1~2, 3~4' 'keeps tildes'
assert_contains "$html" '<td>b</td>' 'renders a table'
assert_not_contains "$html" 'href="javascript:' 'drops a javascript: link'
assert_eq "$html" "$(curl -sS "$url/?r=topic/a")" 'takes a name too'

assert_contains "$html" "<details class=\"trace\" id=\"$call\">" 'folds a call'
assert_contains "$html" "<div class=\"trace assistant\" id=\"$tip\">" 'does not fold a message'

html=$(curl -sS "$url/?r=$root..topic/a")
assert_not_contains "$html" "id=\"$root\">" 'takes a range'
assert_contains "$html" "id=\"$tip\">" 'a range ends at its tip'

# Edit the trace <chain> to the text <text>, in the chain of $tip
edit() {
    curl -sS --data-binary "$2" "$url/edit?r=$tip&h=$1"
}
assert_eq "$tip" "$(edit "$root" $'a\n<b>')" 'an edit that changes nothing gives the same chain'
new=$(edit "$why" $'because\n')
assert_eq $'because\n.' "$(sib show "$new~2:summary"; echo .)" 'edits what the page shows as text'
assert_eq "$root" "$(sib rev-parse "$new~3")" 'keeps what is before'
assert_eq "$(sib log --json "$tip~2..$tip" | jq 'map(.trace)')" \
    "$(sib log --json "$new~2..$new" | jq 'map(.trace)')" 'and the traces after'
new=$(edit "$root" first)
assert_eq 'first 4' "$(sib show "$new~3:content") $(commit_count "$new")" 'edits the first trace'
assert_eq 'no such trace in the chain' "$(edit "$new" x)" 'only edits a trace of the chain'

# Print the events of a job: the display as it is, others as "<name> <data>"
events() {
    curl -sS -m "${2:-10}" "$url/job/$1" | awk '
        /^event: / { name = substr($0, 8) }
        /^data: / { print name "\t" substr($0, 7) }
        /^$/ { name = "" }' | jq -Rrj 'split("\t") as [$name, $data] | $data | fromjson
        | if $name == "" then . else "\($name) \(.)\n" end'
}

# Ask with curl arguments, and print the events of the job
ask() {
    events "$(curl -sS "$@")"
}

head=$(sib rev-parse HEAD 2>&1 || :)
answer=$(ask --data-binary 'more' "$url/?r=$tip")
new=$(sed -n 's/^chain //p' <<<"$answer")
assert_contains "$answer" "chain $new"$'\ndone' 'ask gives the id'
assert_eq "$tip" "$(sib rev-parse "$new~2")" 'ask continues the chain'
assert_contains "$(curl -sS "$url/?r=$tip..$new")" 'mock assistant' 'the range has the new turns'
assert_eq "$head" "$(sib rev-parse HEAD 2>&1 || :)" 'ask leaves HEAD alone'
answer=$(ask --data-binary 'new' "$url/")
assert_eq 2 "$(commit_count "$(sed -n 's/^chain //p' <<<"$answer")")" \
    'ask with no parent starts a conversation'
again=$(ask -X POST "$url/?r=$new" | sed -n 's/^chain //p')
assert_eq "$new" "$(sib rev-parse "$again~1")" 'an empty question sends the chain again'
blank=$(ask --data-binary ' ' "$url/?r=$new" | sed -n 's/^chain //p')
assert_eq ' ' "$(sib show "$blank~1:content")" 'a blank question is sent as it is'
assert_contains "$(ask --data-binary x "$url/?r=$root..$tip")" 'bad parent' 'ask takes no range'
assert_contains "$(ask --data-binary x "$url/?r=nothing")" 'bad parent' 'ask reports an error'
assert_contains "$(index)" ' failed x ' 'and the index does'
assert_eq 'request from another site' \
    "$(curl -sS -H 'Origin: http://evil.example' --data-binary x "$url/")" \
    'another site cannot ask'
assert_eq "unknown host: evil.example" "$(curl -sS -H 'Host: evil.example' "$url/?r=$tip")" \
    'nor read under its own name'


# A job goes on without a reader, and can be read again or stopped
wait_for() {
    local i
    for ((i = 0; i < 100; i++)); do
        ! "$@" || return 0
        sleep 0.1
    done
    fail "timed out: $*"
}
# Start the server again, with <name>=<value> arguments in its environment
restart() {
    kill $webd 2>/dev/null || :
    wait $webd || :
    env "$@" "$RUNTIME/sibwebd" -l "127.0.0.1:$port" &
    webd=$!
    curl -s --retry 10 --retry-connrefused --retry-delay 1 -o /dev/null "$url/"
}
export GATE="$TMPDIR_ROOT/gate"
# What is killed may complain
restart MOCK_SEND_HOOK='trap "echo killed >&2; exit 1" TERM
    echo early >&3; echo $$ >"$GATE.pid"; while [ ! -e "$GATE" ]; do sleep 0.1; done'
html=$(curl -sS "$url/")
assert_contains "$html" "\"/?r=$blank\"" 'the index still lists the jobs of a server before'
assert_contains "$html" "title=\"$root\">a &lt;b&gt;</a>" 'under what they started from'
assert_contains "$html" "\"/?r=$again\"" 'and each fork'
assert_not_contains "$html" "\"/?r=$new\"" 'but not what they went on from'
job=$(curl -sS --data-binary 'slow <q>' "$url/?r=$tip")
wait_for test -s "$GATE.pid"
assert_eq early "$(events "$job" 0.5 2>/dev/null || :)" 'a job streams the display'
html=$(curl -sS "$url/")
assert_contains "${html#*</form>}" "<a href=\"/?job=$job\">" 'the index links to a running job'
assert_contains "$(index)" ' running slow &lt;q&gt; ' \
    'below the form, with the question'
html=$(curl -sS "$url/?job=$job")
assert_contains "$html" "data-job=\"$job\" data-question=\"slow &lt;q&gt;\"" 'a page follows a job'
assert_contains "$html" "id=\"$tip\">" 'from the chain it was asked on'
touch "$GATE"
answer=$(events "$job")
new=$(sed -n 's/^chain //p' <<<"$answer")
assert_contains "$answer" "chain $new"$'\ndone' 'a job outlives its reader'
assert_eq "chain $new"$'\ndone ' "$(events "$job")" 'and keeps only what is not in the chain'
assert_contains "$(curl -sS "$url/?job=$job")" "id=\"$new\">" \
    'a page of it has what is done already'
assert_contains "$(curl -sS "$url/")" "\"/?r=$new\"" \
    'the index lists its chain once done'

rm "$GATE" "$GATE.pid"
job=$(curl -sS --data-binary 'stop' "$url/?r=$blank")
wait_for test -s "$GATE.pid"
curl -sS -X POST "$url/job/$job/cancel"
assert_eq $'early\ndone ' "$(events "$job")" 'a stopped job ends with no error'
assert_contains "$(curl -sS "$url/")" "\"/?r=$blank\"" 'and leaves what it was asked on'
expect_fail 'and leaves no process' kill -0 "$(cat "$GATE.pid")"

rm "$GATE.pid"
curl -sS -o /dev/null --data-binary 'quit' "$url/"
wait_for test -s "$GATE.pid"
kill $webd
wait $webd || :
expect_fail 'the jobs end with the server' kill -0 "$(cat "$GATE.pid")"

# The tool and the API command each leave a process that holds a pipe of the
# job open. The tool runs once, so the next call fails
sib config set sib.tools "$SIB_DIR/tools"
mkdir -p "$SIB_DIR/tools"
cat >"$SIB_DIR/tools/f" <<'EOF'
#!/usr/bin/env bash
sleep 30 >/dev/null 2>&1 &
echo $! >>"$GATE.left"
rm "$0"
EOF
chmod +x "$SIB_DIR/tools/f"
restart MOCK_FUNCTION_CALL=1 MOCK_SEND_HOOK='sleep 30 >/dev/null & echo $! >>"$GATE.left"'
answer=$(events "$(curl -sS -X POST "$url/?r=$tip")" || :)
while read -r pid; do
    kill "$pid" || fail 'the processes are still there'
done <"$GATE.left"
assert_match "$answer" $'\nchain [0-9a-f]{40}\nfailed fatal: no such tool: [^\n]*\n\ndone $' \
    'a job ends before what it leaves behind, with the error after its last chain'
assert_contains "$(index)" ' failed **later** &lt;file&gt;' \
    'the index shows what was sent again'

restart PATH=/nonexistent
assert_contains "$(ask --data-binary x "$url/")" 'failed exec: "sib"' 'reports that sib cannot run'

test_done
