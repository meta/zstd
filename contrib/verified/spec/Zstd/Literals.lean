/-
# Literals section

The literals section is RFC 8878 §3.1.1.3.1: literals come first
in a compressed block, stored raw, as one repeated byte, or
Huffman-compressed with one or four streams. Its header
(§3.1.1.3.1.1) is a 1- to 5-byte little-endian bitfield choosing
the block type and sizes; the four-stream jump table is
§3.1.1.3.1.6.
-/

import Zstd.Basic
import Zstd.Bits
import Zstd.Huffman

namespace Zstd.Literals

open Zstd.Bits


/-- The minimum `Regenerated_Size` of a 4-stream literals
section (§3.1.1.3.1.1, as corrected by RFC Errata 7297). -/
def minFourStreamRegeneratedSize : Nat := 6

/-- Decode the four streams of a 4-stream literals section.

Jump-table layout is §3.1.1.3.1.6. The jump table is 6 bytes of
three 2-byte little-endian fields giving the compressed sizes of
the first three streams, and
`Stream4_Size = Total_Streams_Size - 6 - Stream1_Size - Stream2_Size - Stream3_Size`,
which must be at least 1, so `Total_Streams_Size` below
`Stream1_Size + Stream2_Size + Stream3_Size + 6 + 1` is corruption. -/
def decode4Streams (table : Huffman.Table) (streams : ByteArray)
    (regeneratedSize : Nat) : DecodeResult (Array UInt8) := do
  -- The 4-stream size formats require at least 6 regenerated
  -- bytes (§3.1.1.3.1.1, as corrected by RFC Errata 7297).
  if regeneratedSize < minFourStreamRegeneratedSize then
    throw .regeneratedSizeTooSmall
  let jump : Cursor := { bytes := streams, pos := 0 }
  let (size1, jump) ← (jump.readUIntLE 2)
  let (size2, jump) ← (jump.readUIntLE 2)
  let (size3, _) ← (jump.readUIntLE 2)
  let total := streams.size
  if total < 6 + size1 + size2 + size3 + 1 then
    throw .jumpTableOverrun
  let size4 := total - 6 - size1 - size2 - size3
  let sizes := [size1, size2, size3, size4]
  -- Each stream regenerates `(Regenerated_Size+3)/4` bytes,
  -- the last up to 3 fewer.
  let sizePer := (regeneratedSize + 3) / 4
  let regeneratedSizes := [sizePer, sizePer, sizePer,
    regeneratedSize - 3 * sizePer]
  let body := streams.extract 6 streams.size
  let mut literals : Array UInt8 := #[]
  let mut offset := 0
  for (size, regeneratedSize) in sizes.zip regeneratedSizes do
    let slice := body.extract offset (offset + size)
    offset := offset + size
    let reader ← BackwardBits.fromBytes .huffman slice
    let (decoded, _) ← table.decodeStream reader regeneratedSize
    literals := literals ++ decoded
  return literals

/-- A literals block's type (RFC 8878 §3.1.1.3.1.1): the two
low bits of the literals-section header. -/
inductive LiteralsBlockType where
  | raw
  | rle
  | compressed
  | treeless
  deriving Repr, DecidableEq, BEq, Inhabited


/-- A parsed `Literals_Section_Header` (RFC 8878 §3.1.1.3.1.1):
the block type, the two sizes the header carries, how many
Huffman streams follow, and how many bytes the header itself
occupied. `compressedSize` is only meaningful for compressed and
treeless blocks (it is `0` for raw and RLE blocks). -/
structure LiteralsSectionHeader where
  blockType : LiteralsBlockType
  regeneratedSize : Nat
  compressedSize : Nat
  numStreams : Nat
  headerSize : Nat
  deriving Repr, Inhabited

/-- Parse the `Literals_Section_Header` at the start of `bytes`,
once: peek at the first byte to learn how wide the header is, then
read the whole packed header a single time and slice its fields
out. Returns the header and a cursor just past it. -/
def parseHeader (bytes : ByteArray) :
    DecodeResult (LiteralsSectionHeader × Cursor) := do
  let cursor : Cursor := { bytes, pos := 0 }
  let some firstByte := cursor.peekByte | throw .truncated
  let firstByte := firstByte.toNat
  let blockType := LiteralsBlockType.ofNat (bitField firstByte 0 2)
  let sizeFormat := bitField firstByte 2 2
  let headerSize :=
    if blockType == .raw || blockType == .rle then
      -- Raw/RLE: header is 1, 2, or 3 bytes by size format.
      match sizeFormat with
      | 0 | 2 => 1
      | 1 => 2
      | _ => 3
    else
      -- Compressed/Treeless: header is 3, 4, or 5 bytes.
      match sizeFormat with
      | 0 | 1 => 3
      | 2 => 4
      | _ => 5
  let (packedHeader, cursor) ← (cursor.readUIntLE headerSize)
  if blockType == .raw || blockType == .rle then
    -- Raw or RLE: the header
    -- carries only `Regenerated_Size`. Its width depends on the
    -- size format: 5 bits in the first byte for formats 0 and 2,
    -- 12 bits over two bytes for format 1, and 20 bits over
    -- three bytes for format 3.
    let regeneratedSize := match sizeFormat with
      | 0 | 2 => bitField packedHeader 3 5
      | 1 => bitField packedHeader 4 12
      | _ => bitField packedHeader 4 20
    return (⟨blockType, regeneratedSize, 0, 1, headerSize⟩, cursor)
  -- Compressed or Treeless: the header also
  -- carries `Compressed_Size`, at widths set by the size format.
  -- Format 0 is the one-stream case; the others are 4 streams.
  let (regeneratedSize, compressedSize, numStreams) :=
    match sizeFormat with
    | 0 | 1 => (bitField packedHeader 4 10, bitField packedHeader 14 10,
        if sizeFormat == 0 then 1 else 4)
    | 2 => (bitField packedHeader 4 14, bitField packedHeader 18 14, 4)
    | _ => (bitField packedHeader 4 18, bitField packedHeader 22 18, 4)
  return (⟨blockType, regeneratedSize, compressedSize, numStreams,
    headerSize⟩, cursor)

/-- Decode the literals section at the start of `bytes` (a
compressed block's content).

The header's two low bits select the block type (§3.1.1.3.1.1):
raw is §3.1.1.3.1.2 and RLE is §3.1.1.3.1.3. Compressed and
treeless blocks (§3.1.1.3.1.4) contain Huffman-encoded data;
for a treeless block the Huffman table comes from the previous
compressed literals block or from a dictionary.

`previousTable` is the previous block's Huffman table (or the
dictionary's, for the first block). Returns the literals, the table
to carry forward, and the bytes consumed. -/
def decodeLiterals (previousTable : Option Huffman.Table) (bytes : ByteArray) :
    DecodeResult (Array UInt8 × Option Huffman.Table × Nat) := do
  let (header, cursor) ← parseHeader bytes
  if header.blockType == .raw || header.blockType == .rle then
    if header.blockType == .raw then
      -- Raw: `Regenerated_Size` uncompressed bytes.
      let (literalBytes, _) ← (cursor.readBytes header.regeneratedSize)
      return (literalBytes.data, previousTable,
        header.headerSize + header.regeneratedSize)
    else
      -- RLE: one byte repeated `Regenerated_Size` times.
      let (byte, _) ← (cursor.readByte)
      return (Array.replicate header.regeneratedSize byte, previousTable,
        header.headerSize + 1)
  -- `Compressed_Size` cannot be 0: a compressed block holds
  -- a tree description plus a stream (§3.1.1.3.1.5), and a
  -- treeless block's stream still needs its end-mark byte
  -- (§4.2.2).
  if header.compressedSize == 0 then
    throw .zeroCompressedSize
  -- `Total_Streams_Size = Compressed_Size - Huffman_Tree_Description_Size`
  -- (§3.1.1.3.1.5).
  let mut cursor := cursor
  let table ←
    if header.blockType == .compressed then do
      -- Compressed: a tree description follows
      -- (§3.1.1.3.1.5; format §4.2.1).
      let (table, cursor') ← Huffman.decodeHeader cursor
        Huffman.frameMaxCodeBits
      cursor := cursor'
      pure table
    else
      -- Treeless: reuse the previous table.
      match previousTable with
      | some table => pure table
      | none => throw .missingPreviousTable
  -- The tree description must fit inside `Compressed_Size`.
  if cursor.pos - header.headerSize > header.compressedSize then
    throw .treeDescriptionOverrun
  let streamsTotal := header.compressedSize - (cursor.pos - header.headerSize)
  let (streams, _) ← (cursor.readBytes streamsTotal)
  let literals ←
    if header.numStreams == 1 then do
      -- One Huffman-coded stream (§4.2.2).
      let reader ← BackwardBits.fromBytes .huffman streams
      let (decoded, _) ←
        table.decodeStream reader header.regeneratedSize
      pure decoded
    else
      -- Four streams, split by the jump table.
      decode4Streams table streams header.regeneratedSize
  if literals.size != header.regeneratedSize then
    throw .impossible
  -- Only a compressed block installs a new table for later
  -- treeless blocks (§3.1.1.3.1.4).
  let table' := if header.blockType == .compressed then some table else previousTable
  return (literals, table', header.headerSize + header.compressedSize)

end Zstd.Literals
