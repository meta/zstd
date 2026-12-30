/-
# Top-level decoding

Frames are self-contained and may be concatenated
(RFC 8878 §3.1). Skippable frames (§3.1.2) carry a magic in
`0x184D2A50`-`0x184D2A5F` and a 4-byte little-endian size; they
are skipped and contribute no output.

The multi-frame API here takes all input in one go: concatenated
zstd and skippable frames decode to the concatenation of their
outputs. Empty input is corruption under `strict = true` and
decodes to empty under `strict = false` (the optimized decoder's
behavior). The block-level entry point for a future
streaming API is `Block.decodeCompressedBlock`.

A dictionary is supplied as a `DecodeDictionary`: dictionary
bytes or an already parsed dictionary, defaulting to the parsed
empty dictionary. Bytes are not parsed up front. They are
resolved to a `Dictionary.Dictionary` in `decodeNextFrame`, at
the first frame that is not skippable. RFC 8878 §3.1.2 says
that a decoder must skip a skippable frame and ignore its
content, so a skippable frame has no use for a dictionary.
Empty input has no use for one either. This is the timing of
the C decoder: `ZSTD_decompressMultiFrame` skips a skippable
frame before it calls `ZSTD_decompressBegin_usingDict`, so a
bad dictionary matters only when the input reaches a frame
that is not skippable.
-/

import Zstd.Basic
import Zstd.Bits
import Zstd.Dictionary
import Zstd.Frame

namespace Zstd

open Zstd.Bits

/-- How a caller supplies the dictionary for a decode.

* `.bytes` is a dictionary blob that has not been parsed yet
  (RFC 8878 §5). It is parsed only when a frame needs it; see
  `decodeNextFrame`.
* `.parsed` is a dictionary that has already been parsed (or
  built directly). It is used as it is.

Omitting the dictionary altogether means
`.parsed Dictionary.empty`: no dictionary. -/
inductive DecodeDictionary where
  | bytes (bytes : ByteArray)
  | parsed (dictionary : Dictionary.Dictionary)

instance : Inhabited DecodeDictionary :=
  ⟨.parsed Dictionary.empty⟩

/-- Resolve a decode dictionary to the dictionary a frame is
decoded with. Only `.bytes` can fail: it is parsed under the
caller's configuration, so the 12-bit dictionary Huffman
allowance under `strict = false` applies here, exactly as it
does for a direct call to `Dictionary.parseDictionary`. -/
def DecodeDictionary.resolve (cfg : DecoderConfig) :
    DecodeDictionary → DecodeResult Dictionary.Dictionary
  | .parsed dictionary => .ok dictionary
  | .bytes blob => Dictionary.parseDictionary cfg blob

/-- Decode one frame at the cursor, or skip one skippable frame.
Returns this frame's output (empty for a skippable frame) and the
cursor after the frame. The dictionary is resolved here, only
for a frame that is not skippable, and before the magic check,
so a dictionary error precedes `.badMagic`. -/
def decodeNextFrame (cfg : DecoderConfig) (dict : DecodeDictionary)
    (cursor : Cursor) :
    DecodeResult (Array UInt8 × Cursor) := do
  let (magic, cursor') ← (cursor.readUIntLE 4)
  if Frame.skippableMagicLow <= magic && magic <= Frame.skippableMagicHigh then
    -- Skippable frame: magic, 4-byte size, then that many
    -- bytes, all skipped with no output.
    let (size, cursor') ← (cursor'.readUIntLE 4)
    let cursor' ← (cursor'.skip size)
    return (#[], cursor')
  else
    let resolved ← dict.resolve cfg
    if magic != Frame.zstdMagic then
      throw .badMagic
    else
      Frame.decodeFrameAfterMagic cfg resolved cursor'

/-- Decode concatenated frames over a byte array. Empty input
cannot start a frame (RFC 8878 §3.1.1); the lenient empty arm
is the optimized decoder's behavior (see `DecoderConfig`).

The dictionary input is passed unchanged to every frame and is
resolved inside `decodeNextFrame`. The empty-input check runs
before the loop, so empty input never resolves it, and input
made only of skippable frames never resolves it either. A
`.bytes` input is therefore parsed again at each frame that is
not skippable. That does not change the result: parsing the
same bytes under the same configuration gives the same
dictionary or the same error, and an error stops the call at
the first frame that needs the dictionary. -/
def decodeFrames (cfg : DecoderConfig)
    (dict : DecodeDictionary)
    (input : ByteArray) : DecodeResult (Array UInt8) := do
  if input.isEmpty then
    if cfg.strict then
      throw .emptyInput
    else
      return #[]
  let mut output : Array UInt8 := #[]
  let mut cursor : Cursor := { bytes := input, pos := 0 }
  -- Every frame consumes at least 8 bytes, so the input length
  -- bounds the number of frames (bounded `for`, as in
  -- `Frame.decodeBlocks`, keeps the loop induction-friendly).
  for _ in [0:(input.size + 1)] do
    if cursor.atEnd then
      return output
    let (frameOutput, cursor') ← decodeNextFrame cfg dict cursor
    output := output ++ frameOutput
    cursor := cursor'
  -- Falling through means `input.size + 1` frames were decoded
  -- from `input.size` bytes, but each frame consumes at least
  -- its 4-byte magic, so the cursor must be at the end (and the
  -- loop must have returned) before the passes run out.
  throw .impossible

/-- Decode a whole (possibly multi-frame) input. The dictionary
is the last argument and defaults to no dictionary
(`.parsed Dictionary.empty`). -/
def decode (cfg : DecoderConfig) (input : ByteArray)
    (dict : DecodeDictionary := .parsed Dictionary.empty) :
    DecodeResult (Array UInt8) :=
  decodeFrames cfg dict input

/-- Decode with the strictest configuration. The dictionary
defaults to no dictionary (`.parsed Dictionary.empty`). -/
def decodeStrict (input : ByteArray)
    (dict : DecodeDictionary := .parsed Dictionary.empty) :
    DecodeResult (Array UInt8) :=
  decode strictestConfig input dict

end Zstd
