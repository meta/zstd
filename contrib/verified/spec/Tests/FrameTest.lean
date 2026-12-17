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

/-- With no window limit, a descriptor window above the old
`2^27` streaming default still decodes: window log 28, window
`2^28`, carrying `hello` in a raw block. -/
example : (match Zstd.decode Zstd.strictestConfig
      ⟨#[0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x90, 0x29, 0x00, 0x00,
         0x68, 0x65, 0x6c, 0x6c, 0x6f]⟩ with
    | .ok out => out | .error _ => #[])
    = "hello".toByteArray.data := by decide +kernel

/-- The same frame is rejected when a `some` limit of `2^27`
applies, so the limit is a size the caller opts into. -/
example : (match Zstd.decode
      { Zstd.strictestConfig with maxWindowSize := some (2 ^ 27) }
      ⟨#[0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x90, 0x29, 0x00, 0x00,
         0x68, 0x65, 0x6c, 0x6c, 0x6f]⟩ with
    | .error .windowTooLarge => true | _ => false) = true := by
  decide +kernel

/-- The `some` check compares the window size, not the log:
log 27 with mantissa 7 has window `251658240 > 2^27` and is
rejected at limit `2^27`, while mantissa 0 (window `2^27`)
passes the same limit. -/
example : (match Zstd.Frame.parseHeader (some (2 ^ 27))
      { bytes := ⟨#[0x00, 0x8f]⟩, pos := 0 } with
    | .error .windowTooLarge => true | _ => false) = true := by
  decide +kernel
example : (match Zstd.Frame.parseHeader (some (2 ^ 27))
      { bytes := ⟨#[0x00, 0x88]⟩, pos := 0 } with
    | .ok (header, _) => header.windowSize | .error _ => 0)
    = 134217728 := by decide +kernel

/-- The fixed window-log limit: descriptor log 31 (the top of
the range, window `4026531840` with mantissa 7) passes with no
size limit, while log 32 is rejected even with no size limit.
A single-segment window of `2^32` has no descriptor or log, so
it passes with no size limit; a `some` size limit still
rejects it by size. -/
example : (match Zstd.Frame.parseHeader none
      { bytes := ⟨#[0x00, 0xaf]⟩, pos := 0 } with
    | .ok (header, _) => header.windowSize | .error _ => 0)
    = 4026531840 := by decide +kernel
example : (match Zstd.Frame.parseHeader none
      { bytes := ⟨#[0x00, 0xb0]⟩, pos := 0 } with
    | .error .windowTooLarge => true | _ => false) = true := by
  decide +kernel
example : (match Zstd.decode Zstd.strictestConfig
      ⟨#[0x28, 0xb5, 0x2f, 0xfd, 0x00, 0xb0, 0x29, 0x00, 0x00,
         0x68, 0x65, 0x6c, 0x6c, 0x6f]⟩ with
    | .error .windowTooLarge => true | _ => false) = true := by
  decide +kernel
example : (match Zstd.Frame.parseHeader none
      { bytes := ⟨#[0xe0, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00,
        0x00, 0x00]⟩, pos := 0 } with
    | .ok (header, _) => header.windowSize | .error _ => 0)
    = 4294967296 := by decide +kernel
example : (match Zstd.Frame.parseHeader (some (2 ^ 27))
      { bytes := ⟨#[0xe0, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00,
        0x00, 0x00]⟩, pos := 0 } with
    | .error .windowTooLarge => true | _ => false) = true := by
  decide +kernel
