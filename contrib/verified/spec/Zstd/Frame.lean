/-
# Frames

A Zstandard frame (RFC 8878 §3.1.1) is a 4-byte little-endian
magic (`0xFD2FB528`), a frame header (§3.1.1.1), one or more
blocks (§3.1.1.2), and an optional 4-byte content checksum when
the header requests one (§3.1.1; flag in §3.1.1.1.1.5). The
checksum is the low 4 bytes of XXH64 with seed 0 over the
decoded content.
-/

import Zstd.Basic
import Zstd.Bits
import Zstd.Block
import Zstd.Xxhash64

namespace Zstd.Frame

open Zstd.Bits

def zstdMagic : Nat := 0xFD2FB528
/-- Skippable-frame magics, low and high (RFC 8878 §3.1.2). -/
def skippableMagicLow : Nat := 0x184D2A50
def skippableMagicHigh : Nat := 0x184D2A5F


/-- A parsed frame header (RFC 8878 §3.1.1.1): window size
(§3.1.1.1.2), dictionary ID (§3.1.1.1.3), optional frame content
size (§3.1.1.1.4), and the checksum flag (§3.1.1.1.1.5).

`windowLog` records the source of the window: `some log` for a
`Window_Descriptor` (§3.1.1.1.2), and `none` for a
single-segment frame, whose window is its content size
(§3.1.1.1.1.2). Only `parseHeader`'s fixed `maxWindowLog`
check needs the distinction; the rest of the decoder uses
only `windowSize`. -/
structure Header where
  windowSize : Nat
  windowLog : Option Nat
  dictId : Nat
  frameContentSize : Option Nat
  checksumFlag : Bool
  deriving Repr, Inhabited

/-- Parse a frame header at the cursor (just after the magic).

The frame header (RFC 8878 §3.1.1.1) has variable size, from 2
to 14 bytes depending on optional fields. It starts with the
`Frame_Header_Descriptor` byte (§3.1.1.1.1), whose fields
select the optional `Window_Descriptor`, `Dictionary_ID`, and
`Frame_Content_Size` fields that follow. This parses the fields
only; `parseHeader` adds the window checks. -/
def parseHeaderFields (cursor : Cursor) :
    DecodeResult (Header × Cursor) := do
  let (headerDescriptor, cursor) ← (cursor.readByte)
  let headerDescriptor := headerDescriptor.toNat
  -- Descriptor fields, in bit order (§3.1.1.1.1): content-size
  -- flag (bits 7-6, §3.1.1.1.1.1), single-segment flag (bit 5,
  -- §3.1.1.1.1.2), checksum flag (bit 2, §3.1.1.1.1.5), and
  -- dictionary-ID flag (bits 1-0, §3.1.1.1.1.6). The unused
  -- bit 4 is not interpreted (§3.1.1.1.1.3).
  let contentSizeFlag := bitField headerDescriptor 6 2
  let singleSegment := (bitField headerDescriptor 5 1) == 1
  -- The descriptor's reserved bit (bit 3) must be zero
  -- (§3.1.1.1.1.4).
  if (bitField headerDescriptor 3 1) != 0 then
    throw .reservedBitSet
  let checksumFlag := (bitField headerDescriptor 2 1) == 1
  let dictIdFlag := bitField headerDescriptor 0 2
  -- Stored `Frame_Content_Size` length, from the flag and the
  -- single-segment flag (§§3.1.1.1.1.1, 3.1.1.1.4).
  let contentSizeLength := match contentSizeFlag with
    | 0 => if singleSegment then 1 else 0
    | 1 => 2
    | 2 => 4
    | _ => 8
  -- `Window_Descriptor` (§3.1.1.1.2) is absent when the
  -- single-segment flag is set (§3.1.1.1.1.2); then the window
  -- is the frame content size, read below, and there is no
  -- window log. Otherwise it encodes
  -- `windowLog = 10 + exponent` and
  -- `Window_Size = (1 << windowLog) + (1 << (windowLog - 3)) * mantissa`.
  let ((windowSize, windowLog), cursor) ←
    if singleSegment then pure ((0, none), cursor)
    else do
      let (windowDescriptor, cursor) ← (cursor.readByte)
      let windowDescriptor := windowDescriptor.toNat
      let windowLog := 10 + (bitField windowDescriptor 3 5)
      let windowBase := 2 ^ windowLog
      pure ((windowBase + windowBase / 8 * (bitField windowDescriptor 0 3),
        some windowLog), cursor)
  -- `Dictionary_ID` field size, from its flag (§3.1.1.1.1.6);
  -- the field itself is §3.1.1.1.3.
  let dictIdSize := match dictIdFlag with
    | 0 => 0 | 1 => 1 | 2 => 2 | _ => 4
  let (dictId, cursor) ← (cursor.readUIntLE dictIdSize)
  let (storedContentSize, cursor) ← (cursor.readUIntLE contentSizeLength)
  let (frameContentSize, contentSize) ←
    if contentSizeLength == 0 then pure (none, 0)
    else do
      -- A 2-byte `Frame_Content_Size` is stored offset by 256
      -- (§3.1.1.1.4). The two largest 8-byte values are
      -- reserved and rejected (upstream v0.4.8 entry 0.4.8).
      let size := if contentSizeLength == 2 then storedContentSize + 256 else storedContentSize
      if contentSizeLength == 8 && size >= 2 ^ 64 - 2 then
        throw .reservedFrameContentSize
      pure (some size, size)
  -- A single-segment frame's window is its content size; that case
  -- always has a stored `Frame_Content_Size` (length at least 1).
  let windowSize := if singleSegment then contentSize else windowSize
  return ({ windowSize, windowLog, dictId, frameContentSize, checksumFlag },
    cursor)

/-- Parse the frame header and check its window (a decoder may
reject a window beyond its authorized range, RFC 8878
§3.1.1.1.2). Both checks run here, before any block is decoded.

The first check is fixed: a `Window_Descriptor` window log
above `maxWindowLog` is rejected under every configuration,
as in `lib/`'s header parser. A single-segment frame has no
descriptor, so it is exempt from this check.

The second check is the configuration's optional maximum:
with `maxWindowSize = none` there is no size check; with
`some limit` a window above the limit is rejected. The window
also bounds every offset check in the frame. See
`DecoderConfig` for the limit's semantics. -/
def parseHeader (maxWindowSize : Option Nat) (cursor : Cursor) :
    DecodeResult (Header × Cursor) := do
  let (header, cursor) ← parseHeaderFields cursor
  if let some log := header.windowLog then
    if log > maxWindowLog then
      throw .windowTooLarge
  if let some limit := maxWindowSize then
    if header.windowSize > limit then
      throw .windowTooLarge
  return (header, cursor)

/-- Decode blocks (each via `Block.decodeBlock`) until the block
whose `Last_Block` bit is set (RFC 8878 §3.1.1.2.1).

Returns everything decoded so far (including output before this
call), the cursor after the last block, and the final block context.
-/
def decodeBlocks (blockMax : Nat) (ctx : Block.Ctx) (output : Array UInt8)
    (cursor : Cursor) :
    DecodeResult (Array UInt8 × Cursor × Block.Ctx) := do
  let mut ctx := ctx
  -- The frame output accumulates as an array across blocks. Each
  -- `decodeBlock` call still needs the output so far as a
  -- `ByteArray` prefix; wrapping the array is O(1), once per block.
  let mut produced : Array UInt8 := output
  let mut cursor := cursor
  -- Every block consumes at least its 3-byte header, so the input
  -- length bounds the number of blocks. The bound also lets the
  -- monotonicity proof do induction over the iteration count.
  for _ in [0:(cursor.bytes.size + 1)] do
    let (isLast, blockOutput, cursor', ctx') ←
      Block.decodeBlock blockMax ctx ⟨produced⟩ cursor
    produced := produced ++ blockOutput
    cursor := cursor'
    ctx := ctx'
    if isLast then
      return (produced, cursor, ctx)
  -- Falling through means more blocks were decoded than the
  -- input has bytes, but each block consumes at least its 3-byte
  -- header, so a block with `Last_Block` set (or an error) must
  -- occur before the passes run out.
  throw .impossible

/-- Decode one zstd frame whose magic has already been read and
checked: the cursor is just past the magic. Returns the frame's
output and the cursor just past the frame. -/
def decodeFrameAfterMagic (cfg : DecoderConfig)
    (dict : Dictionary.Dictionary) (cursor : Cursor) :
    DecodeResult (Array UInt8 × Cursor) := do
  let (header, cursor) ← parseHeader cfg.maxWindowSize cursor
  -- A named `Dictionary_ID` must match the dictionary; 0 means
  -- no ID (§§3.1.1.1.3, 5).
  if header.dictId != 0 && dict.id != header.dictId then
    throw .dictionaryIdMismatch
  -- `Block_Maximum_Size` is the smaller of the window and 128 KiB
  -- (§3.1.1.2.4).
  let blockMax := min header.windowSize Block.maxBlockSize
  let ctx := Block.initialCtx cfg header.windowSize dict
  let (output, cursor, _) ← decodeBlocks blockMax ctx #[] cursor
  -- Error precedence follows the optimized decoder
  -- (`ZSTD_decompressFrame` in `lib/decompress/zstd_decompress.c`):
  -- a `Frame_Content_Size` mismatch is reported before the content
  -- checksum is checked.
  -- The decoded size must match `Frame_Content_Size` (§3.1.1.1.4).
  if let some expectedSize := header.frameContentSize then
    if output.size != expectedSize then
      throw .frameContentSizeMismatch
  -- The checksum step advances the cursor only when the flag
  -- is set; produce the ending cursor either way.
  let cursor ←
    if header.checksumFlag then do
      let (stored, cursor) ← (cursor.readUIntLE 4)
      let computed := bitField (Xxhash64.xxh64 ⟨output⟩ 0).toNat 0 32
      if stored != computed then
        throw .checksumMismatch
      pure cursor
    else
      pure cursor
  return (output, cursor)

/-- Decode one zstd frame starting at the cursor (which must point
at the zstd magic). Returns the frame's output and the cursor just
past the frame. -/
def decodeFrame (cfg : DecoderConfig) (dict : Dictionary.Dictionary)
    (cursor : Cursor) : DecodeResult (Array UInt8 × Cursor) := do
  let (magic, cursor) ← (cursor.readUIntLE 4)
  if magic != zstdMagic then
    throw .badMagic
  decodeFrameAfterMagic cfg dict cursor

end Zstd.Frame
