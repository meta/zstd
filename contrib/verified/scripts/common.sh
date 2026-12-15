#!/usr/bin/env bash
# Shared helpers for the contrib/verified test scripts. Sourced, not run.
#
# Environment (all optional; Make sets them when run via `make test`):
#   LAKE          lake executable (default: lake)
#   LEAN          lean executable (default: lean)
#   ZSTD          zstd CLI built from this repo (default: ../../programs/zstd)
#   DECODECORPUS  decodecorpus built from this repo (default: ../../tests/decodecorpus)
#   DATAGEN       datagen built from this repo (default: ../../tests/datagen)
#   DECODER       built ZstdDecoder binary
#                 (default: ../spec/.lake/build/bin/ZstdDecoder)

VERIFIED_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SPEC_DIR="$VERIFIED_ROOT/spec"
SCRIPTS_DIR="$VERIFIED_ROOT/scripts"
REPO_ROOT="$(cd "$VERIFIED_ROOT/../.." && pwd)"

LAKE="${LAKE:-lake}"
LEAN="${LEAN:-lean}"
ZSTD="${ZSTD:-$REPO_ROOT/programs/zstd}"
DECODECORPUS="${DECODECORPUS:-$REPO_ROOT/tests/decodecorpus}"
DATAGEN="${DATAGEN:-$REPO_ROOT/tests/datagen}"
DECODER="${DECODER:-$SPEC_DIR/.lake/build/bin/ZstdDecoder}"

# The decoder and tool paths must be absolute: several suites run
# their drivers from a temp dir, where a relative $DECODER (e.g.
# the Makefile's old spec/.lake/... default) would not resolve.
# Resolve relative paths against the caller's cwd at source time.
_abspath() { # abspath <path-with-slash>
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s/%s\n' "$(cd "$(dirname "$1")" 2>/dev/null && pwd)" "$(basename "$1")" ;;
  esac
}
case "$DECODER" in */*) DECODER="$(_abspath "$DECODER")" ;; esac
case "$ZSTD" in */*) ZSTD="$(_abspath "$ZSTD")" ;; esac
case "$DECODECORPUS" in */*) DECODECORPUS="$(_abspath "$DECODECORPUS")" ;; esac
case "$DATAGEN" in */*) DATAGEN="$(_abspath "$DATAGEN")" ;; esac
export LAKE LEAN ZSTD DECODECORPUS DATAGEN DECODER VERIFIED_ROOT SPEC_DIR

fail=0
note() { printf '%s\n' "$*"; }
check() { # check <name> <status>
  if [ "$2" -eq 0 ]; then note "ok: $1"; else note "FAIL: $1"; fail=1; fi
}

require_exec() { # require_exec <path> <what>
  if [[ ! -x "$1" ]]; then
    note "FAIL: $2 not found or not executable: $1 (build it first, e.g. via make test)"
    exit 1
  fi
}

# Generate deterministic test data with this repo's datagen:
# gen_data <seed> <size> <compressibility-percent> <output>
gen_data() {
  "$DATAGEN" "-g$2" "-s$1" "-P$3" > "$4"
}

# Run the Lean decoder: the built binary when present, else via Lean.
decoder() {
  if [[ -x "$DECODER" ]]; then
    "$DECODER" "$@"
  else
    (cd "$SPEC_DIR" && "$LAKE" env "$LEAN" --run ZstdDecoder.lean -- "$@")
  fi
}

# A temp dir in $tmp, removed on exit. Installs the trap itself:
# signals exit 128+N, cleanup runs once from EXIT and preserves
# the script's real status.
setup_tmp() {
  tmp=
  rc=
  for sig in 1 2 3 13 15; do eval "trap 'exit $((sig + 128))' $sig"; done
  trap 'rc=$?; set +e; rm -rf "$tmp"; exit $rc' EXIT
  tmp=$(mktemp -d) || exit 1
}

finish() { # finish <suite name>
  if [ "$fail" -eq 0 ]; then note "$1 PASSED"; else note "$1 FAILED"; fi
  exit "$fail"
}
