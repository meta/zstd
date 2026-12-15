/- Tests for `Zstd.Bits`: bit fields, cursors, and backward bit reads.

set_option applies to kernel evaluation of cursor reads. Compiling this file runs the tests. -/
import Zstd

set_option maxRecDepth 100000

open Zstd.Bits

example : (match Zstd.Bits.BackwardBits.fromBytes .sequences ⟨#[0x80]⟩ with
    | .ok r => r.remaining | .error _ => 999) = 7 := by decide +kernel
example : (match Zstd.Bits.BackwardBits.fromBytes .sequences ⟨#[0x80]⟩ with
    | .ok r => (match r.readValue 1 with | .ok (n, r2) => (n, r2.remaining) | .error _ => (999, 999)) | .error _ => (999, 999)) = (0, 6) := by decide +kernel
example : bitField 0xAB 0 4 = 11 := rfl
example : bitField 0xAB 4 4 = 10 := rfl
example : bitField 0xFF 0 8 = 255 := rfl
example : bitField 0x1234 8 8 = 0x12 := rfl

example : (Cursor.mk ⟨#[0x34, 0x12, 0x78]⟩ 0).remaining = 3 := rfl
example : (Cursor.mk ⟨#[0x34]⟩ 1).atEnd = true := rfl
example : (match (Cursor.mk ⟨#[0x34, 0x12]⟩ 0).readUIntLE 2 with
    | .ok (n, c) => (n, c.pos) | .error _ => (0, 0)) = (0x1234, 2) := by decide +kernel
example : (Cursor.mk ⟨#[0x34]⟩ 0).readUIntLE 2
    = .error .truncated := rfl
example : (match (Cursor.mk ⟨#[0x34, 0x12]⟩ 0).readByte with
    | .ok (b, c) => (b, c.pos) | .error _ => (0, 0)) = (0x34, 1) := by decide +kernel
example : (Cursor.mk ⟨#[]⟩ 0).readByte = .error .truncated := rfl
example : (match (Cursor.mk ⟨#[0x34, 0x12]⟩ 0).skip 2 with
    | .ok c => c.pos | .error _ => 99) = 2 := by decide +kernel
example : (Cursor.mk ⟨#[0x34]⟩ 0).skip 2 = .error .truncated := rfl

