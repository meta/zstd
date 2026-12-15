#!/usr/bin/env bash
# Lean unit tests (spec/Tests/*.lean). Each file is a set of
# `example`s checked by elaboration (kernel evaluation), so
# running the file through Lean is running the tests.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

setup_tmp

note "== build library =="
(cd "$SPEC_DIR" && "$LAKE" build Zstd) >"$tmp/build.log" 2>&1
check "lake build Zstd" $?
if [ "$fail" -ne 0 ]; then cat "$tmp/build.log"; finish "UNIT TESTS"; fi

note "== Lean unit tests (spec/Tests) =="
for t in "$SPEC_DIR"/Tests/*.lean; do
  name="$(basename "$t" .lean)"
  (cd "$SPEC_DIR" && "$LAKE" env "$LEAN" "Tests/$name.lean") >"$tmp/last.out" 2>"$tmp/last.err"
  s=$?
  if [ $s -ne 0 ]; then cat "$tmp/last.out" "$tmp/last.err"; fi
  check "$name" $s
done

finish "UNIT TESTS"
