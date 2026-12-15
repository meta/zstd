/- Tests for `Zstd.Frame`: single-frame decoding. Compiling this file runs the tests. -/
import Zstd

set_option maxRecDepth 100000

example : (match Zstd.Frame.decodeFrame Zstd.strictestConfig Zstd.Dictionary.empty
      { bytes := ⟨#[0x28, 0xb5, 0x2f, 0xfd, 0x24, 0x16, 0xb1, 0x00, 0x00, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0x20, 0x77, 0x6f, 0x72, 0x6c, 0x64, 0x20, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0x20, 0x7a, 0x73, 0x74, 0x64, 0x81, 0x0f, 0x3c, 0x4d]⟩, pos := 0 } with
    | .ok (out, cursor) => (out, cursor.pos) | .error _ => (#[], 0))
    = ("hello world hello zstd".toByteArray.data, 35) := by decide +kernel
example : (match Zstd.Frame.decodeFrame Zstd.strictestConfig Zstd.Dictionary.empty
      { bytes := ⟨#[0x00, 0x01]⟩, pos := 0 } with
    | .error .truncated => true | _ => false) = true := by decide +kernel
example : Zstd.Frame.zstdMagic = 0xFD2FB528 := rfl
