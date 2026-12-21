#!/usr/bin/env bash
# Generic axiom gate for a Lake project (in the shape of proofcert's axiom audit).
#
# Verifies that the proofs are correct (Lean kernel checks every
# proof during `lake build`) and that every theorem declared in
# the theorems module — discovered automatically, never listed by
# hand here — depends only on the stated axioms
# {propext, Classical.choice, Quot.sound}: no sorryAx, no custom
# axioms. See check_axioms.py and ../README.md.
#
# Usage:
#   ./check_axioms.sh [--project DIR] [--module MODULE] [--exclude PATH ...]
#
# Defaults: --project is the spec/ directory next to this script's
# parent (contrib/verified/spec when run in-tree), --module is
# Theorems (Theorems.lean at the package root). A dotted module
# ( Cert.Theorems ) audits the theorems defined in that module.
# --exclude skips a project-relative file/dir in the source scan
# (repeatable; for vendored dependencies inside the project).
#
# Environment:
#   LAKE  lake executable (default: lake)
#   LEAN  lean executable (default: lean)
# Both may be bare names on PATH or explicit paths. $LAKE alone
# would suffice when $LEAN is the toolchain's lean (lake env
# resolves it), but the probes invoke $LEAN directly.
#
# Dependencies: Lean toolchain (pinned by the target project's
# lean-toolchain, via elan), bash, python3 (standard library only).
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# In-tree default: ../spec (contrib/verified layout). When these
# scripts are copied into another project's root, that project's
# own directory is the default instead.
if [[ -f "$script_dir/../spec/lakefile.toml" ]]; then
  project="$(cd "$script_dir/.." && pwd)/spec"
else
  project="$script_dir"
fi
module="Theorems"
excludes=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --project) project="${2:?--project needs a directory}"; shift 2 ;;
    --module) module="${2:?--module needs a name}"; shift 2 ;;
    --exclude) excludes+=("${2:?--exclude needs a path}"); shift 2 ;;
    -h|--help) sed -n '2,32p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "check_axioms.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done

# Canonicalise --project: check_axioms.py resolves --source-root
# from inside the project, so a relative path would be doubled.
project="$(cd "$project" && pwd)"

LAKE="${LAKE:-lake}"
LEAN="${LEAN:-lean}"
export LAKE LEAN

have_tool() {
  case "$1" in
    */*) [[ -x "$1" ]] ;;
    *) command -v "$1" >/dev/null 2>&1 ;;
  esac
}
for tool in "$LAKE" "$LEAN" python3; do
  if ! have_tool "$tool"; then
    echo "check_axioms.sh: missing dependency: $tool not found." >&2
    echo "Install the Lean toolchain with elan (see ../README.md), then re-run." >&2
    exit 1
  fi
done

cd "$project"

echo "== toolchain =="
"$LEAN" --version
"$LAKE" --version

echo "== lake build (kernel checks all proofs) =="
"$LAKE" build
# The theorems module may not be a default target; build it too.
"$LAKE" build "$module"

echo "== axiom audit (discover theorems, #print axioms, source scan) =="
py_args=(--source-root "$project" --module "$module" --lake "$LAKE" --lean "$LEAN")
for e in "${excludes[@]:-}"; do
  [[ -n "$e" ]] && py_args+=(--exclude "$e")
done
python3 "$script_dir/check_axioms.py" "${py_args[@]}"

echo "ALL PROOF CHECKS PASSED"
