/- Tests for `Zstd.Block`: raw/RLE/reserved block decoding. Compiling this file runs the tests. -/
import Zstd

set_option maxRecDepth 100000

open Zstd

example : (match Block.decodeBlock 1024
      (Block.initialCtx strictestConfig 1024 Dictionary.empty) (History.forBlock ⟨#[]⟩ #[] 1024)
      { bytes := ⟨#[0x11, 0x00, 0x00, 0x68, 0x69]⟩, pos := 0 } with
    | .ok (isLast, out, cursor, _) => (isLast, out, cursor.pos)
    | .error _ => (false, #[], 0))
    = (true, #[104, 105], 5) := by decide +kernel
example : (match Block.decodeBlock 1024
      (Block.initialCtx strictestConfig 1024 Dictionary.empty) (History.forBlock ⟨#[]⟩ #[] 1024)
      { bytes := ⟨#[0x33, 0x00, 0x00, 0x41]⟩, pos := 0 } with
    | .ok (isLast, out, cursor, _) => (isLast, out, cursor.pos)
    | .error _ => (false, #[], 0))
    = (true, #[65, 65, 65, 65, 65, 65], 4) := by decide +kernel
example : (match Block.decodeBlock 1024
      (Block.initialCtx strictestConfig 1024 Dictionary.empty) (History.forBlock ⟨#[]⟩ #[] 1024)
      { bytes := ⟨#[0x17, 0x00, 0x00]⟩, pos := 0 } with
    | .error .reservedBlockType => true | _ => false)
    = true := by decide +kernel
example : (match Block.decodeBlock 0
      (Block.initialCtx strictestConfig 1024 Dictionary.empty) (History.forBlock ⟨#[]⟩ #[] 1024)
      { bytes := ⟨#[0x11, 0x00, 0x00, 0x68, 0x69]⟩, pos := 0 } with
    | .error .blockTooLarge => true | _ => false)
    = true := by decide +kernel
