#!/usr/bin/env bash
# Copyright 2026 Hee-Suk Kim <hskim@dilluti0n.com>
# SPDX-License-Identifier: GPL-3.0-only

test_description='Pi extension, driven by pi/t/*.test.mjs

Needs node and the Pi packages; PI_NODE_MODULES names the node_modules
that holds @earendil-works/pi-coding-agent (default: the installed Pi).'
. "$(dirname -- "$0")/test-lib.sh"

pi=$HOME/.pi/agent/install
pi=${PI_NODE_MODULES:-$pi/releases/$(cat "$pi/current-version" 2>/dev/null || :)/node_modules}
command -v node >/dev/null || test_skip 'no node'
[[ -d $pi/@earendil-works/pi-coding-agent ]] || test_skip 'no Pi packages; set PI_NODE_MODULES'

# The extension and the tests import Pi's packages by name.
work=$TMPDIR_ROOT/pi
mkdir "$work"
ln -s "$pi" "$work/node_modules"
cp "$SOURCE_DIR/pi/sib.ts" "$SOURCE_DIR"/pi/t/*.mjs "$work/"

for t in "$SOURCE_DIR"/pi/t/*.test.mjs; do
    name=${t##*/}
    if out=$(cd "$work" && SIB_DIR=$TMPDIR_ROOT/${name%%.*}/store node "$name" 2>&1); then
        pass "$name"
    else
        printf '%s\n' "$out" >&2
        fail "$name"
    fi
done

test_done
