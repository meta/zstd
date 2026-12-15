/- Tests for `Zstd.Literals`: raw/RLE literal sections. Compiling this file runs the tests. -/
import Zstd

set_option maxRecDepth 100000

open Zstd

example : (match Literals.decodeLiterals none ⟨#[0x10, 0x68, 0x69]⟩ with
    | .ok (b, _, n) => (b, n) | .error _ => (#[], 0))
    = ("hi".toByteArray.data, 3) := by decide +kernel
example : (match Literals.decodeLiterals none ⟨#[0x29, 0x41]⟩ with
    | .ok (b, _, n) => (b, n) | .error _ => (#[], 0))
    = ("AAAAA".toByteArray.data, 2) := by decide +kernel
example : (match Literals.decodeLiterals none ⟨#[]⟩ with
    | .error .truncated => true | _ => false) = true := by decide +kernel
example : (match Literals.decodeLiterals none ⟨#[0x10, 0x68]⟩ with
    | .error .truncated => true | _ => false) = true := by decide +kernel

/-! ## Sequence code tables and offset resolution -/

