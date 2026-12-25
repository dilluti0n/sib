#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='sib remote, fetch and push between two stores'
. "$(dirname -- "$0")/test-lib.sh"

REMOTE=$TMPDIR_ROOT/remote.git
git init -q --bare "$REMOTE"
A=$TMPDIR_ROOT/a B=$TMPDIR_ROOT/b
for store in "$A" "$B"; do
    SIB_DIR=$store sib init >/dev/null 2>&1
    SIB_DIR=$store sib remote add origin "$REMOTE"
done

on_remote() {
    git --git-dir="$REMOTE" "$@"
}

export SIB_DIR=$A
assert_eq '+refs/conv/*:refs/remotes/origin/*' "$(sib git config remote.origin.fetch)" \
    'remote add maps the conversations of the remote'
root=$(sib chain-jsonl <<<'{"role":"user","content":"start"}')
one=$(sib chain-jsonl -p "$root" <<<'{"role":"assistant","content":"one"}')
two=$(sib chain-jsonl -p "$one" <<<'{"role":"user","content":"two"}')
other=$(sib chain-jsonl -p "$root" <<<'{"role":"assistant","content":"other"}')

sib push origin "$one" topic/x 2>/dev/null
assert_eq "$one" "$(on_remote rev-parse refs/conv/topic/x)" 'push stores the chain in refs/conv/'
assert_eq "$one" "$(sib rev-parse origin/topic/x)" 'push updates the remote name'
sib push origin "$two" topic/x 2>/dev/null
assert_eq "$two" "$(on_remote rev-parse refs/conv/topic/x)" 'push fast-forwards'
expect_fail 'push refuses to drop chains on the remote' sib push origin "$other" topic/x
assert_eq "$two" "$(on_remote rev-parse refs/conv/topic/x)" 'a refused push leaves the remote alone'
sib push -f origin "$other" topic/x 2>/dev/null
assert_eq "$other" "$(on_remote rev-parse refs/conv/topic/x)" 'push -f overwrites'
assert_eq "$other $two" "$(sib git rev-parse origin/topic/x 'refs/remotes/origin/topic/x@{1}' 2>/dev/null |
    tr '\n' ' ' | sed 's/ $//')" 'the remote name keeps a reflog'
sib save y "$root" 2>/dev/null
sib push origin y 2>/dev/null
assert_eq "$root" "$(on_remote rev-parse refs/conv/y)" 'push of a saved name keeps the name'
expect_fail 'push needs <name> for a chain without a name' sib push origin "$one"
expect_fail 'push needs <name> for a suffix' sib push origin 'y~0'
expect_fail 'push rejects an invalid name' sib push origin "$one" 'x~1'
expect_fail 'push needs a configured remote' sib push nowhere "$one" x
sib save -d y

export SIB_DIR=$B
sib fetch origin 2>/dev/null
assert_eq "$other $root" "$(sib rev-parse origin/topic/x) $(sib rev-parse origin/y)" \
    'fetch <remote> updates every remote name'
assert_eq '' "$(sib ls-refs refs/conv/)" 'fetch leaves saved names alone'

export SIB_DIR=$A
sib push -f origin "$two" topic/x 2>/dev/null
sib push -f origin "$one" y 2>/dev/null
export SIB_DIR=$B
out=$(sib fetch origin/topic/x 2>/dev/null)
assert_eq "$two" "$out" 'fetch <remote>/<name> prints the chain'
assert_eq "$two $root" "$(sib rev-parse origin/topic/x) $(sib rev-parse origin/y)" \
    'fetch <remote>/<name> updates only that name'
assert_eq "$other" "$(sib rev-parse 'refs/remotes/origin/topic/x@{1}')" \
    'a forced update keeps the old chain in the reflog'

out=$(sib fetch origin/topic/x mine 2>/dev/null)
assert_eq "$two $two" "$out $(sib rev-parse conv/mine)" 'fetch <remote>/<name> <name2> saves it'
expect_fail 'fetch takes no suffix' sib fetch 'origin/topic/x~1'

out=$(sib fetch "origin/$root" first 2>/dev/null)
assert_eq "$root $root" "$out $(sib rev-parse conv/first)" 'fetch <remote>/<hash> fetches a chain inside a conversation'
expect_fail 'fetch cannot expand a short hash on the remote' sib fetch "origin/${root:0:12}"
assert_contains "$(sib fetch "origin/${root:0:12}" 2>&1)" 'full one' 'a short hash gets a hint'

on_remote update-ref -d refs/conv/y
sib fetch origin 2>/dev/null
assert_eq "$root" "$(sib rev-parse origin/y)" 'fetch never deletes remote names'


expect_fail 'remote add rejects / in the name' sib remote add origin/mirror "$REMOTE"
sib git remote add raw "$REMOTE"
sib git config --unset-all remote.raw.fetch
expect_fail 'fetch refuses a remote without a refspec to refs/remotes' sib fetch raw
sib git config remote.raw.fetch '+refs/conv/*:refs/remotes/origin/*'
expect_fail 'fetch of a name refuses a refspec to another remote' sib fetch raw/topic/x
# git would guess refs/heads/stray for a bare destination
on_remote update-ref refs/heads/stray "$root"
expect_fail 'push refuses a refspec to another remote' sib push raw "$one" stray
assert_eq "$root" "$(on_remote rev-parse refs/heads/stray)" 'a branch of the same name is left alone'
assert_contains "$(sib remote)" raw 'other arguments go to git remote'

test_done
