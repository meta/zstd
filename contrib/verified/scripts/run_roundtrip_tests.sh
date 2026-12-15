#!/usr/bin/env bash
# Round-trips: datagen generates the data (deterministic, any
# size), $ZSTD compresses, the Lean decoder decompresses, output
# must match byte for byte. Empty and one-byte inputs are kept as
# explicit edge inputs, not generated data.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

setup_tmp
require_exec "$ZSTD" "zstd CLI (\$ZSTD)"
require_exec "$DATAGEN" "datagen (\$DATAGEN)"

note "== round-trips vs \$ZSTD (datagen data) =="
for spec in "11:100KB:P90:rep" "12:50KB:P0:rand" "13:64KB:P50:mix" "14:500KB:P90:big"; do
  seed="${spec%%:*}"; rest="${spec#*:}"
  size="${rest%%:*}"; rest="${rest#*:}"
  proba="${rest%%:*}"; proba="${proba##*P}"; name="${spec##*:}"
  srcf="$tmp/$name.bin"
  gen_data "$seed" "$size" "$proba" "$srcf"
  for lvl in 1 3 19; do
    "$ZSTD" -q -f "-$lvl" "$srcf" -o "$tmp/t.zst" 2>/dev/null || continue
    decoder "$tmp/t.zst" "$tmp/t.out" >"$tmp/last.out" 2>"$tmp/last.err"
    s=$?
    if [ $s -eq 0 ] && cmp -s "$tmp/t.out" "$srcf"; then
      note "ok: round-trip $name lvl$lvl"
    else
      note "FAIL: round-trip $name lvl$lvl"; sed -n '1,2p' "$tmp/last.err"; fail=1
    fi
  done
done

note "== edge inputs =="
: > "$tmp/empty.bin"
printf 'x' > "$tmp/one.bin"
for srcf in "$tmp/empty.bin" "$tmp/one.bin"; do
  for lvl in 1 3; do
    "$ZSTD" -q -f "-$lvl" "$srcf" -o "$tmp/t.zst" 2>/dev/null || continue
    decoder "$tmp/t.zst" "$tmp/t.out" >"$tmp/last.out" 2>"$tmp/last.err" && \
      cmp -s "$tmp/t.out" "$srcf"
    check "round-trip edge $(basename "$srcf") lvl$lvl" $?
  done
done

finish "ROUNDTRIP TESTS"
