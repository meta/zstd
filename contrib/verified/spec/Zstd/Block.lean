/-
# Block decompression

A compressed block (RFC 8878 §3.1.1.3) has a literals section
and a sequences section; executing the sequences against the
literals and history produces the block output (§3.1.1.4). The
decoder state a block needs is the history within `Window_Size`,
the recent offsets, the previous Huffman table for treeless
literals (§3.1.1.3.1.4), and the previous FSE table set for
`Repeat_Mode` (§3.1.1.3.2.1). That per-frame state is the `Ctx`
below. Raw and RLE blocks change none of it; only compressed
blocks do.
-/

import Zstd.Basic
import Zstd.Bits
import Zstd.Dictionary
import Zstd.Literals
import Zstd.Sequences
import Zstd.Execution

namespace Zstd.Block

/-- State carried across the blocks of one frame. -/
structure Ctx where
  cfg : DecoderConfig
  windowSize : Nat
  /-- History before this frame's output, as `Execution` sees it:
  the dictionary content at frame start. A streaming caller that
  decodes block by block through `decodeBlock` replaces this with
  round-buffer history (`.window`) as the buffer slides. -/
  externalHistory : ExternalHistory := .window ⟨#[]⟩
  huffmanTable : Option Huffman.Table := none
  seqTables : Option Sequences.Tables := none
  reps : Execution.Reps := {}
  deriving Inhabited

/-- Initial block context for a frame: tables and repeat offsets come
from the dictionary when present (RFC 8878 §§5, 3.1.1.5), and the
dictionary content is the external history until the window slides
past it (§5). -/
def initialCtx (cfg : DecoderConfig) (windowSize : Nat)
    (dict : Dictionary.Dictionary) : Ctx :=
  { cfg, windowSize, externalHistory := .dictionary dict.content,
    huffmanTable := dict.huffmanTable, seqTables := dict.seqTables, reps := dict.reps }

/-- The largest `Block_Maximum_Size` can be: 128 KiB, however large
`Window_Size` is (RFC 8878 §3.1.1.2.4). -/
def maxBlockSize : Nat := 131072

/-- Decode one compressed block's content (the bytes after its
3-byte block header). `output` is the frame output before this block.
Returns this block's output and the updated context. This is the
block-level entry point a streaming API can build on. -/
def decodeCompressedBlock (ctx : Ctx) (output : ByteArray)
    (content : ByteArray) :
    DecodeResult (Array UInt8 × Ctx) := do
  let (literals, huffmanTable', litConsumed) ←
    Literals.decodeLiterals ctx.huffmanTable content
  let seqBytes := content.extract litConsumed content.size
  let (seqs, seqTables') ←
    Sequences.decodeSequencesSection ctx.seqTables seqBytes
  let (blockOut, reps') ← Execution.executeSequences ctx.cfg
    ctx.windowSize (min ctx.windowSize maxBlockSize)
    ctx.externalHistory output ⟨literals⟩ seqs ctx.reps
  return (blockOut,
    { ctx with huffmanTable := huffmanTable', seqTables := seqTables', reps := reps' })

/-- A block's `Block_Type` (RFC 8878 §3.1.1.2.2): the two-bit
field in the block header. -/
inductive BlockType where
  | raw
  | rle
  | compressed
  | reserved
  deriving Repr, DecidableEq, BEq, Inhabited

/-- A parsed block: the header fields and the content bytes,
before any execution (RFC 8878 §3.1.1.2). For an `RLE_Block`
`content` is the single repeated byte and `blockSize` is the
repeat count; for the other types `content` is `blockSize`
bytes. Parsing is separate from execution so the wire format
can be exercised without running any sequences. -/
structure Parsed where
  isLast : Bool
  blockType : BlockType
  blockSize : Nat
  content : ByteArray
  deriving Inhabited

/-- Parse one block at the cursor: read its 3-byte header and
slice out the content, without executing anything.

The block header (RFC 8878 §3.1.1.2) is a 3-byte
little-endian value with `Last_Block` in bit 0 (§3.1.1.2.1),
`Block_Type` in bits 1-2 (§3.1.1.2.2), and `Block_Size` in
bits 3-23 (§3.1.1.2.3). The reserved block type is corrupt, and
a block's content is bounded by `Block_Maximum_Size`, the
smaller of `Window_Size` and 128 KiB (§3.1.1.2.4). -/
def parseBlock (blockMax : Nat) (cursor : Bits.Cursor) :
    DecodeResult (Parsed × Bits.Cursor) := do
  let (blockHeader, cursor') ← cursor.readUIntLE 3
  let isLast := (Bits.bitField blockHeader 0 1) == 1
  let blockType := BlockType.ofNat (Bits.bitField blockHeader 1 2)
  let blockSize := Bits.bitField blockHeader 3 21
  match blockType with
  | .raw =>
    -- `Raw_Block`: content is `Block_Size` uncompressed bytes.
    if blockSize > blockMax then
      throw .blockTooLarge
    let (content, cursor') ← cursor'.readBytes blockSize
    return ({ isLast, blockType, blockSize, content }, cursor')
  | .rle =>
    -- `RLE_Block`: one content byte, repeated `Block_Size` times.
    -- The single content byte must itself fit Block_Maximum_Size.
    if blockSize > blockMax || blockMax == 0 then
      throw .blockTooLarge
    let (byte, cursor') ← cursor'.readByte
    return ({ isLast, blockType, blockSize, content := ⟨#[byte]⟩ },
      cursor')
  | .compressed =>
    -- `Compressed_Block`: `Block_Size` bytes of compressed data.
    if blockSize > blockMax then
      throw .blockTooLarge
    let (content, cursor') ← cursor'.readBytes blockSize
    return ({ isLast, blockType, blockSize, content }, cursor')
  | .reserved =>
    throw .reservedBlockType

/-- Execute a parsed block against the frame output so far.
`output` is the frame output before this block (the prefix
matches may reach into). Returns this block's output and the
updated context. A decompressed block is also bounded by
`Block_Maximum_Size` (RFC 8878 §3.1.1.2.4). -/
def executeBlock (blockMax : Nat) (ctx : Ctx) (output : ByteArray)
    (parsed : Parsed) :
    DecodeResult (Array UInt8 × Ctx) := do
  match parsed.blockType with
  | .raw =>
    return (parsed.content.data, ctx)
  | .rle =>
    -- `parseBlock` stores exactly one content byte.
    match parsed.content[0]? with
    | some byte =>
      return (Array.replicate parsed.blockSize byte, ctx)
    | none => throw .impossible
  | .compressed =>
    let (blockOutput, ctx') ←
      decodeCompressedBlock ctx output parsed.content
    if blockOutput.size > blockMax then
      throw .decompressedBlockTooLarge
    return (blockOutput, ctx')
  | .reserved =>
    throw .reservedBlockType

/-- Decode one block at the cursor: parse its header and
content, then execute it. `output` is the frame output before
this block. Returns whether this was the last block, *this
block's* output, the cursor after the block, and the updated
context; `Frame` accumulates the block outputs into the frame
output itself. This is the composed streaming entry point on
top of `parseBlock` and `executeBlock`. -/
def decodeBlock (blockMax : Nat) (ctx : Ctx) (output : ByteArray)
    (cursor : Bits.Cursor) :
    DecodeResult (Bool × Array UInt8 × Bits.Cursor × Ctx) := do
  let (parsed, cursor') ← parseBlock blockMax cursor
  let (blockOutput, ctx') ← executeBlock blockMax ctx output parsed
  return (parsed.isLast, blockOutput, cursor', ctx')

end Zstd.Block
