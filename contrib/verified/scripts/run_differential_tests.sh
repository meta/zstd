#!/usr/bin/env bash
# All differential suites against the C tools built from this repo.
# Each suite is a separate script so it can be run (and debugged)
# on its own; this orchestrator just runs them in order and
# reports an aggregate result.
#
# Required environment (Make sets these; see common.sh for the
# repo-relative defaults): $ZSTD, $DECODECORPUS, $DATAGEN, and a
# built Lean decoder ($DECODER, or the lake fallback in common.sh).
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

for suite in roundtrip frame datagen decodecorpus fuzz; do
  note "===== $suite ====="
  start=$SECONDS
  bash "$SCRIPTS_DIR/run_${suite}_tests.sh"
  s=$?
  note "----- $suite took $((SECONDS - start))s -----"
  check "$suite suite" $s
done

finish "DIFFERENTIAL TESTS"
