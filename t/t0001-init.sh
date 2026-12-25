#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='sib init and the dispatcher'

. "$(dirname -- "$0")/test-lib.sh"

sib init >/dev/null 2>&1

[[ -d $SIB_DIR ]] ||
    fail "sib init did not create the store"
pass "sib init creates the store"

initial_head=$(sib symbolic-ref HEAD)
assert_eq \
    "refs/conv/scratch" \
    "$initial_head" \
    "fresh store uses the internal unborn ref"

expect_fail \
    "fresh store has no scratch ref" \
    sib show-ref refs/conv/scratch

expect_fail \
    "fresh unborn HEAD does not resolve to a chain" \
    sib rev-parse HEAD

status=$(sib status)
assert_contains "$status" "(unborn)" \
    "status reports unborn HEAD"

printf 'first turn' | sib ask -c >/dev/null

head_before_reinit=$(sib git rev-parse HEAD)
assert_contains "$status" $'Vendor:   openai\nEndpoint: https://api.openai.com/v1/responses\nModel:    gpt-6-luna' \
    "fresh store uses the openai vendor"

assert_eq 'sib plm openai' "$(sib config get vendor.openai.apiCmd)" \
    "fresh store sets the API command"

assert_eq "$(cd "$RUNTIME" && pwd -P)/tools" "$(sib config get sib.tools)" \
    "fresh store uses the installed tools"
assert_eq "ok" \
    "$(jq -nc '{type:"function_call", call_id:"c", name:"bash", content:({command:"echo ok"}|tojson)}' |
        sib tool run | jq -r .content)" \
    "fresh store can run the bash tool"

sib config unset sib.tools
config_before_reinit=$(sib config list)

sib init >/dev/null 2>&1

assert_eq "$head_before_reinit" "$(sib git rev-parse HEAD)" \
    "reinitialization preserves HEAD"

assert_eq "$config_before_reinit" "$(sib config list)" \
    "reinitialization preserves configuration"

switch_err=$(
    export SIB_DIR="$TMPDIR_ROOT/unborn-store"
    sib init >/dev/null 2>&1
    c=$(printf '{"content":"x"}' | sib chain-jsonl)
    sib switch "$c" 2>&1 >/dev/null | sed "s/$c/C/g; s/${c:0:7}/c/"
) || fail "switch from an unborn HEAD failed"

assert_eq "switch to C (c) from (unborn)" \
    "$switch_err" \
    "switch from an unborn HEAD reports it without git errors"

expect_fail \
    "init rejects unexpected positional arguments" \
    sib init unexpected

expect_fail \
    "dispatcher rejects an unknown command" \
    sib command-that-does-not-exist

expect_fail \
    "commands reject a non-Sib SIB_DIR" \
    env SIB_DIR="$TMPDIR_ROOT/not-a-store" "$RUNTIME/sib" status

mkdir -p "$TMPDIR_ROOT/not-a-store"

expect_fail \
    "commands reject an existing non-Git SIB_DIR" \
    env SIB_DIR="$TMPDIR_ROOT/not-a-store" "$RUNTIME/sib" status

test_done
