/-
# Huffman coding

Huffman coding is RFC 8878 §4.2. The format limits code length
to 11 bits for frame tables (§4.2.1); the 12-bit dictionary-table
case under `strict = false` is the optimized decoder's behavior,
parameterized in `Basic`.

Weights (§4.2.1) represent literal symbols from zero up to the
last present symbol (excluded; its weight is deduced). A
present symbol's bit count is
`Max_Number_of_Bits + 1 - Weight`; an absent symbol has weight 0.
At least one symbol must have weight 1, or the data is corrupt.
-/

import Zstd.Basic
import Zstd.Bits
import Zstd.Fse

namespace Zstd.Huffman

open Zstd.Bits

/-- One lookup-table entry for a present symbol: the symbol, and
how many bits its code consumes. The code's value is not stored:
decoding only needs to know which symbol a slot stands for and
how many bits to consume. -/
structure Entry where
  symbol : Nat
  numBits : Nat
  deriving Repr, DecidableEq, Inhabited

/-- Maximum Huffman code length, in bits, for a table read from a
frame: at most 11 bits. A dictionary's table
may use 12 bits under `strict = false`. -/
def frameMaxCodeBits : Nat := 11

/-- Maximum Huffman code length, in bits, for a dictionary's
table under `strict = false`: one bit beyond the frame cap
(`frameMaxCodeBits`). -/
def dictionaryMaxCodeBits : Nat := 12

/-- The most weights a Huffman tree description may transmit:
the last weight is deduced rather than transmitted (§4.2.1.2). -/
def maxWeights : Nat := 255

/-- The accuracy-log cap for the FSE table describing Huffman
weights (§4.2.1.2). -/
def maxWeightAccuracyLog : Nat := 6

/-- A canonical Huffman decoding table. `entries` has
`2 ^ maxNumBits` slots, indexed by the next `maxNumBits` bits of
the stream (RFC 8878 §§4.2.1.3, 4.2.2). A present symbol fills
every slot whose top `numBits` bits are its code, so a lookup
directly gives the symbol and how many bits it actually
consumes. -/
structure Table where
  maxNumBits : Nat
  entries : Array Entry
  deriving Repr, Inhabited

/-- A table the literals decoder can run without hitting
`.impossible`: at most 12 bits deep (11 in frames per
RFC 8878 §4.2.1; 12 only for dictionaries under
`strict = false`), every slot filled with an entry that reads
at least one bit for a byte symbol. Tables built by
`buildFromWeights` under a code-length cap have it (with the
tighter cap); `Dictionary.checked` checks it for
tables built by hand. -/
def Table.WellFormed (table : Table) : Prop :=
  table.maxNumBits ≤ dictionaryMaxCodeBits ∧ table.entries.size = 2 ^ table.maxNumBits ∧
    ∀ i (hi : i < table.entries.size),
      table.entries[i].numBits ≠ 0 ∧ table.entries[i].symbol ≤ maxSymbolValue

/-- Executable form of `Table.WellFormed`: the same three
conditions, checked entry by entry. -/
def Table.isWellFormed (table : Table) : Bool :=
  table.maxNumBits ≤ dictionaryMaxCodeBits &&
    table.entries.size == 2 ^ table.maxNumBits &&
    table.entries.all (fun e => e.numBits != 0 && e.symbol ≤ maxSymbolValue)

/-- The checker decides `Table.WellFormed`. -/
theorem Table.isWellFormed_iff (table : Table) :
    table.isWellFormed = true ↔ table.WellFormed := by
  simp only [Table.isWellFormed, Table.WellFormed, Bool.and_eq_true,
    Array.all_eq_true, beq_iff_eq, bne_iff_ne, decide_eq_true_eq,
    and_assoc]

/-- Build a table from the transmitted weights. The last present
symbol's weight is not transmitted; per the spec, it is deduced so
that the sum of `2^(Weight-1)` over present symbols completes to a
power of two.

The lookup table is filled directly in the canonical order of
RFC 8878 §4.2.1.3 (longest codes first, ties by natural symbol
order). A symbol with a `numBits`-bit code occupies the next
`2 ^ (maxNumBits - numBits)` lookup slots, so the slots are
exactly the canonical codes' ranges, without materializing the
code values. -/
def buildFromWeights (weights : List Nat) (maxCodeBits : Nat) :
    DecodeResult Table := do
  -- A weight above `maxCodeBits + 1` cannot describe a code under
  -- this table's length cap (`Number_of_Bits` would not be
  -- positive); reject it here, where the weights are known,
  -- instead of letting it surface later through the Kraft sum.
  -- Sum of `2^(Weight-1)` over present symbols.
  let mut weightSum := 0
  for weight in weights do
    if weight > maxCodeBits + 1 then
      throw .weightTooLarge
    if weight != 0 then
      weightSum := weightSum + 2 ^ (weight - 1)
  -- No present symbol at all describes no code.
  if weightSum == 0 then
    throw .emptyWeights
  -- The weights complete to a power of two; the leftover gives
  -- the last symbol's weight (§4.2.1).
  let maxBits := Fse.highestBit weightSum + 1
  let leftover := 2 ^ maxBits - weightSum
  if leftover == 0 || (leftover &&& (leftover - 1)) != 0 then
    throw .badWeightSum
  let lastWeight := Fse.highestBit leftover + 1
  let fullWeights := weights ++ [lastWeight]
  -- At least two present symbols, and one of weight 1 (§4.2.1).
  if fullWeights.countP (· != 0) < 2 then
    throw .tooFewSymbols
  if !fullWeights.contains 1 then
    throw .noWeightOneSymbol
  -- `Number_of_Bits = Max_Number_of_Bits + 1 - Weight` (0 if
  -- absent; §4.2.1.3), kept as `(symbol, numBits)` pairs so no
  -- indexing is needed below.
  let symbolBits : List (Nat × Nat) := fullWeights.zipIdx.map
    (fun (weight, symbol) =>
      (symbol, if weight == 0 then 0 else maxBits + 1 - weight))
  let mut maxNumBits := 0
  for (_, numBits) in symbolBits do
    maxNumBits := max maxNumBits numBits
  if maxNumBits > maxCodeBits then
    throw .codeLengthTooLarge
  -- Fill the lookup slots in canonical order: longest codes
  -- first, ties by symbol order. Weight order is code-length
  -- order (weight 1 is the longest code), and `symbolBits` is
  -- already in symbol order, so iterating weights outward from
  -- 1 visits the present symbols in canonical order with no
  -- sorting. Each present symbol fills the next
  -- `2 ^ (maxNumBits - numBits)` slots; the code is complete
  -- exactly when those blocks end at the table size.
  let mut entries : Array Entry := Array.replicate (2 ^ maxNumBits)
    { symbol := 0, numBits := 0 }
  let mut nextIndex := 0
  for weight in [1:maxBits + 1] do
    let numBits := maxBits + 1 - weight
    for (symbol, symbolNumBits) in symbolBits do
      if symbolNumBits == numBits then
        let slotCount := 2 ^ (maxNumBits - numBits)
        if nextIndex + slotCount > entries.size then
          throw .incompleteCode
        for offset in [0:slotCount] do
          entries ← entries.setOrImpossible (nextIndex + offset)
            { symbol, numBits }
        nextIndex := nextIndex + slotCount
  if nextIndex != entries.size then
    throw .incompleteCode
  return { maxNumBits, entries }

/-- Decode `numSymbols` symbols from one stream.

The stream must be exactly consumed by the required number of
symbols (RFC 8878 §4.2.2). -/
def Table.decodeStream (table : Table) (reader : BackwardBits) (numSymbols : Nat) :
    DecodeResult (Array UInt8 × BackwardBits) := do
  let mut reader := reader
  let mut output : Array UInt8 := Array.mkEmpty numSymbols
  for _ in [0:numSymbols] do
    -- Every slot of a built table holds a present symbol, so a
    -- missing slot or a zero-bit entry is `.impossible`.
    let index := reader.peekValue table.maxNumBits
    let some entry := table.entries[index]? | throw .impossible
    if entry.numBits == 0 then
      throw .impossible
    if reader.remaining < entry.numBits then
      throw (.streamTruncated reader.stream)
    reader := reader.consume entry.numBits
    output := output.push entry.symbol.toUInt8
  if !reader.isExhausted then
    throw (.streamNotConsumed .huffman)
  return (output, reader)

/-- Decode a Huffman tree description at the cursor.

Tree descriptions: the first byte says how the weights are
stored (§4.2.1.1). Values `>= 128` are the direct
representation, each weight a 4-bit field, encoded forward with
two weights to a byte, the first weight in the top four bits and
the second in the bottom four. Smaller values are the compressed
size of an FSE-compressed weights stream (§4.2.1.2; see
`Fse.Table.decodeInterleaved2`).

`maxCodeBits` is `frameMaxCodeBits` for frame tables, and one more
for dictionary tables under `strict = false`. Returns the table
and the advanced cursor. -/
def decodeHeader (cursor : Cursor) (maxCodeBits : Nat) :
    DecodeResult (Table × Cursor) := do
  let (header, cursor) ← (cursor.readByte)
  let header := header.toNat
  if header >= 128 then
    -- Direct representation: `header - 127` symbols,
    -- two 4-bit weights per byte, first in the top four bits.
    let symbolCount := header - 127
    let (bytes, cursor) ← (cursor.readBytes ((symbolCount + 1) / 2))
    let mut weights : List Nat := []
    for byte in bytes.data do
      let byte := byte.toNat
      weights := weights ++ [bitField byte 4 4, bitField byte 0 4]
    weights := weights.take symbolCount
    let table ← buildFromWeights weights maxCodeBits
    return (table, cursor)
  else
    -- FSE-compressed weights: `header` is the compressed size,
    -- holding a table description then the 2-state stream.
    let (stream, cursor) ← (cursor.readBytes header)
    let forwardBits : ForwardBits :=
      { bytes := stream, bitPos := 0, stream := .fseWeights }
    -- Caps for the weights stream (§4.2.1.2): accuracy log 6,
    -- at most 255 weights out, and no named symbol above the
    -- largest valid weight (`maxCodeBits`), even if that symbol
    -- is never output.
    let (weightTable, forwardBits) ←
      Fse.decodeTable forwardBits maxWeightAccuracyLog maxCodeBits
    let rest := stream.extract forwardBits.bytesConsumed stream.size
    let reader ← BackwardBits.fromBytes .fseWeights rest
    let weights ← weightTable.decodeInterleaved2 reader maxWeights
    let weights : List Nat := weights.map (·.toNat)
    let table ← buildFromWeights weights maxCodeBits
    return (table, cursor)

end Zstd.Huffman
