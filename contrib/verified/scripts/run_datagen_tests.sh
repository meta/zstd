#!/usr/bin/env bash
# datagen cases: synthetic data from this repo's datagen, at
# several seeds, sizes and compressibility ratios, compressed by
# $ZSTD at several levels/options and decoded by the Lean decoder.
# Covers plain round-trips (including multi-megabyte data, which
# is only practical from a generator) and dictionary compression
# with dictionaries trained from datagen samples, plus raw
# datagen dictionaries.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

setup_tmp
require_exec "$ZSTD" "zstd CLI (\$ZSTD)"
require_exec "$DATAGEN" "datagen (\$DATAGEN)"

# compress_with <zstd-args...> ; reads $tmp/data.bin / $tmp/data.zst
roundtrip() { # roundtrip <label> <data-file> <decoder-dict-or-empty> [zstd-args...]
  local label="$1" src="$2" dict="${3:-}"
  shift 3
  "$ZSTD" -q -f "$@" "$src" -o "$tmp/data.zst" 2>/dev/null || return 0
  if [ -n "$dict" ]; then
    decoder "$tmp/data.zst" "$tmp/data.out" "$dict" >"$tmp/last.out" 2>"$tmp/last.err"
  else
    decoder "$tmp/data.zst" "$tmp/data.out" >"$tmp/last.out" 2>"$tmp/last.err"
  fi
  local s=$?
  if [ $s -eq 0 ] && cmp -s "$tmp/data.out" "$src"; then
    note "ok: $label"
  else
    note "FAIL: $label"; sed -n '1,2p' "$tmp/last.err"; fail=1
  fi
}

note "== datagen round-trips (datagen | \$ZSTD | Lean decoder) =="
for seed in 1 7 42; do
  for spec in "1KB:P50" "64KB:P90" "200KB:P10"; do
    size="${spec%%:*}"; proba="${spec##*:P}"
    gen_data "$seed" "$size" "$proba" "$tmp/data.bin"
    for opt in "-1" "-3" "-19" "--long=25" "-C"; do
      roundtrip "datagen seed$seed $size P$proba opt$opt" "$tmp/data.bin" "" $opt
    done
  done
done

note "== datagen large round-trips =="
# One or two levels per large input: re-decoding megabytes at
# every level dominates the suite time for little extra coverage
# (levels are already swept at smaller sizes above).
for spec in "3:1MB:P90:-1 -19" "5:2MB:P30:-3" "9:1MB:P0:-3"; do
  seed="${spec%%:*}"; rest="${spec#*:}"; size="${rest%%:*}"; rest2="${rest#*:}"
  proba="${rest2%%:*}"; proba="${proba##*P}"; opts="${spec##*:}"
  gen_data "$seed" "$size" "$proba" "$tmp/data.bin"
  for opt in $opts; do
    roundtrip "datagen large seed$seed $size P$proba opt$opt" "$tmp/data.bin" "" $opt
  done
done

note "== datagen dictionary compression (trained dictionary) =="
mkdir -p "$tmp/samples"
for i in $(seq 1 16); do
  gen_data $((100 + i)) "8KB" 90 "$tmp/samples/s$i.bin"
done
"$ZSTD" -q --train "$tmp/samples"/*.bin -o "$tmp/dict.bin" 2>/dev/null
check "train dictionary from datagen samples" $?
for spec in "201:8KB:P90" "202:64KB:P90" "203:1MB:P90"; do
  seed="${spec%%:*}"; rest="${spec#*:}"; size="${rest%%:*}"; proba="${rest##*:P}"
  gen_data "$seed" "$size" "$proba" "$tmp/data.bin"
  for opt in "-1" "-3" "-19" "-C"; do
    roundtrip "trained-dict seed$seed $size opt$opt" "$tmp/data.bin" "$tmp/dict.bin" -D "$tmp/dict.bin" $opt
  done
done

note "== datagen dictionary compression (raw dictionary) =="
gen_data 77 "16KB" 90 "$tmp/rawdict.bin"
for spec in "301:32KB:P90" "302:200KB:P50"; do
  seed="${spec%%:*}"; rest="${spec#*:}"; size="${rest%%:*}"; proba="${rest##*:P}"
  gen_data "$seed" "$size" "$proba" "$tmp/data.bin"
  for opt in "-1" "-3"; do
    roundtrip "raw-dict seed$seed $size opt$opt" "$tmp/data.bin" "$tmp/rawdict.bin" -D "$tmp/rawdict.bin" $opt
  done
done

note "== wrong dictionary is rejected =="
gen_data 401 "16KB" 90 "$tmp/data.bin"
"$ZSTD" -q -f -D "$tmp/dict.bin" "$tmp/data.bin" -o "$tmp/data.zst"
gen_data 402 "16KB" 90 "$tmp/samples/other.bin"
"$ZSTD" -q --train "$tmp/samples/other.bin" -o "$tmp/dict2.bin" 2>/dev/null || \
  "$ZSTD" -q --train "$tmp/samples"/*.bin --maxdict=1024 -o "$tmp/dict2.bin" 2>/dev/null
if [ -s "$tmp/dict2.bin" ]; then
  decoder "$tmp/data.zst" "$tmp/data.out" "$tmp/dict2.bin" 2>/dev/null
  [ $? -ne 0 ]
  check "formatted-dict frame rejected with wrong dictionary" $?
else
  note "skip: could not train a second dictionary"
fi

finish "DATAGEN TESTS"
