# Verified zstd (Lean specification)

An executable, human-readable Lean 4 specification of the
Zstandard frame format, with machine-checked theorems about the
parameterized decoder, plus differential tests against the C
decoder in this repository.

The specification is a functional decoder. Its comments cite
RFC 8878 (and its errata) by section, with
`doc/zstd_compression_format.md` normative where it is newer.
Where the optimized C decoder departs from the format, the Lean
code is parameterized (a `DecoderConfig` ordered from the
strictest to the loosest decoder) rather than silently matching
either side; see `spec/Zstd/Basic.lean`.

This proves properties of the Lean decoder — config monotonicity
and that the internal `DecodeError.impossible` marker is
unreachable (statements in `spec/Theorems.lean`, proofs in
`spec/Zstd/Proofs/`). It does **not** yet prove that the C
decoder in `lib/` matches this specification; that certification
is the next step, and this directory's axiom gate is built to be
reused on it (see "The axiom gate" below).

## Layout

| Path | Contents |
| --- | --- |
| `spec/Zstd/*.lean` | the decoder: Basic, History, Bits, Fse, Huffman, Literals, Sequences, Execution, Block, Dictionary, Xxhash64, Frame, Decode |
| `spec/Zstd/Proofs/` | proof implementation detail (History, Monotonicity, Impossible) |
| `spec/Theorems.lean` | the human-reviewed theorem statements — the contract |
| `spec/Tests/*.lean` | example-based unit tests, one file per spec module (`Fse` ↔ `FseTest`, etc.) |
| `spec/ZstdDecoder.lean` | file-to-file decoder executable for testing (`ZstdDecoder input.zst output.bin [dict] [--loose]`) |
| `scripts/check_axioms.*` | proof gate: kernel build + axiom audit |
| `scripts/run_*_tests.sh` | modular test suites (unit, roundtrip, frame, datagen, decodecorpus, fuzz) and their orchestrator `run_differential_tests.sh` |
| `Makefile` | `make` builds the decoder; `make test` runs everything |

## Dependencies

* Lean toolchain `leanprover/lean4:v4.35.0` with `lake` — pinned
  in `spec/lean-toolchain`, installed by
  [elan](https://github.com/leanprover/elan):
  `curl -sSf https://raw.githubusercontent.com/leanprover/elan/master/elan-init.sh | sh -s -- -y --default-toolchain none`
  and `$HOME/.elan/bin` on `PATH`. The spec package uses Lean
  core only (no Mathlib; `spec/lake-manifest.json` declares no dependencies).
* `bash`, `python3` (standard library only), `make`, and a C
  toolchain for the repo's own `zstd`, `decodecorpus`, and
  `datagen` (built by `make test` from this repository).
* Override any executable with `$LAKE`, `$LEAN`, `$ZSTD`,
  `$DECODECORPUS`, `$DATAGEN`, `$DECODER` (see the Makefile).

## Building and testing

```sh
make            # builds spec/.lake/build/bin/ZstdDecoder
make test       # proof gate + unit tests + differential tests
make test-proofs
make test-unit
make test-differential
```

`make test` is budgeted to finish in under 10 minutes in CI:
the `ZstdDecoder` executable is built optimized (`-O3`, see
`spec/lakefile.toml`), the decodecorpus suite decodes its
hundreds of files in parallel, and the GitHub workflow is
capped at 15 minutes. It builds `programs/zstd`,
`tests/decodecorpus`, and `tests/datagen` from this repo and
passes them to the test
scripts as `$ZSTD`, `$DECODECORPUS`, and `$DATAGEN`. The
differential suites check that the Lean decoder accepts the
same valid frames (`decodecorpus`, `datagen` at several
seeds/levels, round-trips, dictionaries, checksums, multi-frame
and skippable frames) and never produces different bytes than
the C decoder on mutated frames. The older all-in-one harness
in the development tree is split here into one script per suite
under `scripts/`, with shared setup in `scripts/common.sh`.

## The axiom gate

`scripts/check_axioms.sh --project spec` kernel-checks every
proof and then audits every theorem declared in
`spec/Theorems.lean`: Lean discovers them from the environment,
`#print axioms` probes confirm each one depends only on Lean's
three core axioms (`propext`, `Classical.choice`, `Quot.sound`
— no `sorryAx`, no project axioms), and a source scan rejects
the constructs that could forge or bypass that check (adopted from
proofcert's axiom audit, which is not vendored here). No theorem names are listed by
hand anywhere in the gate; `Theorems.lean` is the source of
truth. The same scripts run on any Lake project:

```sh
scripts/check_axioms.sh --project /path/to/another-project
scripts/check_axioms.sh --project /path/to/zstd-cert --module ZstdCert.Theorems
```

That is the intended reuse for the future certification that
the C decoder matches this spec: its final theorems live in one
module, and this gate certifies their axiom hygiene. Whether
those statements are the right claim, and ProofCert's
extraction/provenance checks, remain separate gates.
