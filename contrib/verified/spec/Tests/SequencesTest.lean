/- Tests for `Zstd.Sequences`: code tables and sequence sections. Compiling this file runs the tests. -/
import Zstd

set_option maxRecDepth 100000

open Zstd

example : (match Sequences.literalLengthCodeInfo 0 with
    | .ok c => (c.baseline, c.bitCount) | .error _ => (999, 999))
    = (0, 0) := by decide +kernel
example : (match Sequences.literalLengthCodeInfo 20 with
    | .ok c => (c.baseline, c.bitCount) | .error _ => (999, 999))
    = (24, 2) := by decide +kernel
example : (match Sequences.matchLengthCodeInfo 0 with
    | .ok c => (c.baseline, c.bitCount) | .error _ => (999, 999))
    = (3, 0) := by decide +kernel

example : (match Sequences.decodeSequencesSection none ⟨#[0x00]⟩ with
    | .ok (seqs, tables) => (seqs.size, tables.isSome)
    | .error _ => (999, true)) = (0, false) := by decide +kernel
example : (match Sequences.decodeSequencesSection none ⟨#[]⟩ with
    | .error .truncated => true | _ => false) = true := by decide +kernel

