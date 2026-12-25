#!/usr/bin/env bash
# Differential fuzz: mutated frames are fed to both $ZSTD and the
# Lean decoder. A case where both accept but produce different
# bytes is a failure. Accept/reject disagreements are counted and
# printed (the optimized decoder is deliberately more permissive
# in places, so counts alone are not a failure), but wrong bytes
# always are.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

setup_tmp
require_exec "$ZSTD" "zstd CLI (\$ZSTD)"
require_exec "$DATAGEN" "datagen (\$DATAGEN)"

gen_data 99 "16KB" 80 "$tmp/base.txt"
"$ZSTD" -q -f -3 "$tmp/base.txt" -o "$tmp/base.zst"

note "== differential fuzz (mutated frames, no wrong bytes allowed) =="
DECODER_BIN="$DECODER" ZSTD_BIN="$ZSTD" VERIFIED_SPEC="$SPEC_DIR" \
LAKE_BIN="$LAKE" LEAN_BIN="$LEAN" python3 - "$tmp" <<'PY' || check "differential fuzz driver" 1
import os, random, subprocess, sys
tmp = sys.argv[1]
decoder = os.environ["DECODER_BIN"]
zstd = os.environ["ZSTD_BIN"]
spec = os.environ["VERIFIED_SPEC"]
use_binary = os.path.isfile(decoder) and os.access(decoder, os.X_OK)

def lean_decode(frame, out):
    if use_binary:
        cmd = [decoder, frame, out]
    else:
        cmd = [os.environ["LAKE_BIN"], "env", os.environ["LEAN_BIN"],
               "--run", "ZstdDecoder.lean", "--", frame, out]
    return subprocess.run(cmd, cwd=spec, capture_output=True).returncode == 0

base = open(os.path.join(tmp, "base.zst"), "rb").read()
# Control: the unmutated frame must be accepted by both with the
# same bytes, or the accept/agree path below proves nothing.
z = subprocess.run([zstd, "-q", "-d", "-f", os.path.join(tmp, "base.zst"),
                    "-o", os.path.join(tmp, "ctl.ref")], capture_output=True)
if z.returncode != 0 or not lean_decode(os.path.join(tmp, "base.zst"),
                                        os.path.join(tmp, "ctl.out")):
    print("fuzz control FAILED: unmutated frame not accepted by both decoders")
    sys.exit(1)
if open(os.path.join(tmp, "ctl.ref"), "rb").read() != open(os.path.join(tmp, "ctl.out"), "rb").read():
    print("fuzz control FAILED: unmutated frame decoded differently")
    sys.exit(1)
print("fuzz control: unmutated frame agrees")
random.seed(42)
agree = both_reject = lean_only = zstd_only = wrong = 0
for i in range(48):
    data = bytearray(base)
    for _ in range(random.randint(1, 3)):
        data[random.randrange(len(data))] = random.randrange(256)
    if i % 4 == 3:
        data = data[: random.randrange(1, len(data))]
    fpath = os.path.join(tmp, "fz.zst")
    open(fpath, "wb").write(bytes(data))
    z = subprocess.run([zstd, "-q", "-d", "-f", fpath, "-o", os.path.join(tmp, "fz.ref")],
                       capture_output=True)
    lok = lean_decode(fpath, os.path.join(tmp, "fz.out"))
    zok = z.returncode == 0
    if zok and lok:
        ref = open(os.path.join(tmp, "fz.ref"), "rb").read()
        out = open(os.path.join(tmp, "fz.out"), "rb").read()
        if ref == out:
            agree += 1
        else:
            wrong += 1
    elif not zok and not lok:
        both_reject += 1
    elif lok:
        lean_only += 1
    else:
        zstd_only += 1
print(f"fuzz: agree={agree} both_reject={both_reject} lean_only={lean_only} "
      f"zstd_only={zstd_only} wrong_bytes={wrong}")
if wrong:
    sys.exit(1)
PY
finish "DIFFERENTIAL FUZZ"
