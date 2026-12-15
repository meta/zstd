/- Tests for `Zstd.Dictionary`: empty, raw, and formatted dictionaries. Compiling this file runs the tests. -/
import Zstd

set_option maxRecDepth 100000

example : Zstd.Dictionary.empty.content = ⟨#[]⟩ := rfl
example : (Zstd.Dictionary.raw "abc".toByteArray).content.data = #[97, 98, 99] := rfl
example : (match Zstd.Dictionary.parseDictionary Zstd.strictestConfig ⟨#[]⟩ with
    | .ok d => (d.id, d.isFormatted, d.content.data) | .error _ => (999, true, #[1]))
    = (0, false, #[]) := by decide +kernel
example : (match Zstd.Dictionary.parseDictionary Zstd.strictestConfig "abc".toByteArray with
    | .ok d => (d.id, d.isFormatted, d.content.data) | .error _ => (999, true, #[1]))
    = (0, false, #[97, 98, 99]) := by decide +kernel
example : (match Zstd.Dictionary.parseDictionary Zstd.strictestConfig
      ⟨#[0x37, 0xa4, 0x30, 0xec, 0x01, 0x00, 0x00, 0x00, 0x80, 0x10, 0x10, 0x3f, 0x10, 0x3f, 0x10, 0x3f, 0x04, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41]⟩ with
    | .ok d => (d.isFormatted, d.content.size) | .error _ => (false, 999))
    = (true, 16) := by decide +kernel
