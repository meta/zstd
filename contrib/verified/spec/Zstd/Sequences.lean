/-
# Sequences section

The sequences section is RFC 8878 §3.1.1.3.2: literal-length,
offset, and match-length symbols are interleaved in one
bitstream after a header and optional per-type tables
(§3.1.1.3.2.1). Its size is the block size minus the literals
section size (§3.1.1.3.2).

Each sequence decoded here still carries the raw `offsetValue`;
repeat-offset resolution happens later, at execution
(`Execution.resolveOffset`).
-/

import Zstd.Basic
import Zstd.Bits
import Zstd.Fse

namespace Zstd.Sequences

open Zstd.Bits

/-- One decoded sequence, as a tuple of (`literals_length`,
`offset_value`, `match_length`) in the format's terms
(RFC 8878 §3.1.1.4): copy `literalLength` literals, then a match
of `matchLength` bytes at the offset encoded by `offsetValue`
(`offsetValue ≤ 3` selects a repeat offset, §3.1.1.5). -/
structure Sequence where
  literalLength : Nat
  offsetValue : Nat
  matchLength : Nat
  deriving Repr, DecidableEq, Inhabited

/-- A complete set of sequence FSE tables: one per symbol type,
as resolved by a block with sequences or carried by a formatted
dictionary. Whether such a set is present at all is the caller's
question, so the fields that carry tables between blocks (and
from dictionaries) are `Option Tables`. Used for `Repeat_Mode`
(RFC 8878 §3.1.1.3.2.1): the table used in the previous
`Compressed_Block` with `Number_of_Sequences > 0` is used again,
or, in the first block, the dictionary's table. -/
structure Tables where
  literalLength : Fse.Table
  offset : Fse.Table
  matchLength : Fse.Table
  deriving Inhabited

/-- What a literals- or match-length code contributes:
the value starts at `baseline` and is extended by `bitCount`
raw bits read from the bitstream. -/
structure CodeInfo where
  baseline : Nat
  bitCount : Nat
  deriving Repr, DecidableEq, Inhabited

/-- The literals-length code table as data, shared by every call
(built once, not per sequence). RFC 8878 §3.1.1.3.2.1.1,
Table 16. -/
def literalLengthCodes : Array (Nat × Nat) :=
  #[(0, 0), (1, 0), (2, 0), (3, 0), (4, 0), (5, 0), (6, 0), (7, 0),
   (8, 0), (9, 0), (10, 0), (11, 0), (12, 0), (13, 0), (14, 0), (15, 0),
   (16, 1), (18, 1), (20, 1), (22, 1), (24, 2), (28, 2), (32, 3), (40, 3),
   (48, 4), (64, 6), (128, 7), (256, 8), (512, 9), (1024, 10), (2048, 11),
   (4096, 12), (8192, 13), (16384, 14), (32768, 15),
   (65536, 16)]

/-- The match-length code table as data, shared by every call.
RFC 8878 §3.1.1.3.2.1.1, Table 17. -/
def matchLengthCodes : Array (Nat × Nat) :=
  #[(3, 0), (4, 0), (5, 0), (6, 0), (7, 0), (8, 0), (9, 0), (10, 0),
   (11, 0), (12, 0), (13, 0), (14, 0), (15, 0), (16, 0), (17, 0), (18, 0),
   (19, 0), (20, 0), (21, 0), (22, 0), (23, 0), (24, 0), (25, 0), (26, 0),
   (27, 0), (28, 0), (29, 0), (30, 0), (31, 0), (32, 0), (33, 0), (34, 0),
   (35, 1), (37, 1), (39, 1), (41, 1), (43, 2), (47, 2), (51, 3), (59, 3),
   (67, 4), (83, 4), (99, 5), (131, 7), (259, 8), (515, 9), (1027, 10),
   (2051, 11), (4099, 12), (8195, 13), (16387, 14), (32771, 15),
   (65539, 16)]

/-- Literals-length code → its baseline and bit count, from the
literals-length code table (codes `0` to `35`; RFC 8878
§3.1.1.3.2.1.1). A code outside the table is `.impossible`:
sequence tables are built for this symbol type, so their entries
only carry codes in range. -/
def literalLengthCodeInfo (code : Nat) : DecodeResult CodeInfo :=
  match literalLengthCodes[code]? with
  | some (baseline, bitCount) => .ok { baseline, bitCount }
  | none => .error .impossible

/-- Match-length code → its baseline and bit count, from the
match-length code table (codes `0` to `52`; RFC 8878
§3.1.1.3.2.1.1). A code outside the table is `.impossible` for
the same reason. -/
def matchLengthCodeInfo (code : Nat) : DecodeResult CodeInfo :=
  match matchLengthCodes[code]? with
  | some (baseline, bitCount) => .ok { baseline, bitCount }
  | none => .error .impossible

/-- Everything that distinguishes one sequence symbol type from
another: how many codes it has, the largest accuracy log its FSE
table description may use, and its predefined table. Keeping the
three in one record means the literal-length, offset, and
match-length limits cannot drift apart when one changes. -/
structure SymbolType where
  /-- Number of codes: codes run from `0` to `numCodes - 1`. -/
  numCodes : Nat
  /-- Largest accuracy log a table description may use. -/
  maxAccuracyLog : Nat
  /-- The predefined table (`Predefined_Mode`). -/
  predefined : Fse.Table
  deriving Inhabited

/-- The largest code of a symbol type. -/
def SymbolType.maxSymbol (symbolType : SymbolType) : Nat :=
  symbolType.numCodes - 1

/-- The accuracy-log cap for literal-length and match-length
table descriptions (§3.1.1.3.2.1). -/
def maxSequenceAccuracyLog : Nat := 9

/-- The accuracy-log cap for offset table descriptions
(§3.1.1.3.2.1). -/
def maxOffsetAccuracyLog : Nat := 8

/-- The largest offset code (§3.1.1.3.2.1.1). -/
def maxOffsetCode : Nat := 31

/-- Literal lengths: codes `0` to `35` (§3.1.1.3.2.1.1), accuracy
log at most 9 (§3.1.1.3.2.1). -/
def literalLengthSymbolType : SymbolType where
  numCodes := literalLengthCodes.size
  maxAccuracyLog := maxSequenceAccuracyLog
  predefined := Fse.literalLengthPredefined

/-- Offsets: codes `0` to `N`, with this decoder's limit
  `N = 31` (§3.1.1.3.2.1.1), accuracy log at most 8
  (§3.1.1.3.2.1). -/
def offsetSymbolType : SymbolType where
  numCodes := maxOffsetCode + 1
  maxAccuracyLog := maxOffsetAccuracyLog
  predefined := Fse.offsetPredefined

/-- Match lengths: codes `0` to `52` (§3.1.1.3.2.1.1), accuracy
log at most 9 (§3.1.1.3.2.1). -/
def matchLengthSymbolType : SymbolType where
  numCodes := matchLengthCodes.size
  maxAccuracyLog := maxSequenceAccuracyLog
  predefined := Fse.matchLengthPredefined

/-- A well-formed table for one symbol type: a well-formed FSE
table (see `Fse.Table.WellFormed`) whose entries only carry codes
of this type, so the code tables above always have an entry for
them. -/
def SymbolType.WellFormedTable (symbolType : SymbolType)
    (table : Fse.Table) : Prop :=
  table.WellFormed ∧
    match table with
    | .rle symbol => symbol < symbolType.numCodes
    | .normal _ entries =>
      ∀ i (hi : i < entries.size),
        entries[i].symbol < symbolType.numCodes

/-- Executable form of `SymbolType.WellFormedTable`: the FSE
conditions plus this type's code bound, checked entry by entry. -/
def SymbolType.isWellFormedTable (symbolType : SymbolType)
    (table : Fse.Table) : Bool :=
  table.isWellFormed &&
    match table with
    | .rle symbol => symbol < symbolType.numCodes
    | .normal _ entries =>
      entries.all (fun e => e.symbol < symbolType.numCodes)

/-- A table set is well-formed when each of its tables is
well-formed for its symbol type. -/
def Tables.WellFormed (tables : Tables) : Prop :=
  literalLengthSymbolType.WellFormedTable tables.literalLength ∧
    offsetSymbolType.WellFormedTable tables.offset ∧
    matchLengthSymbolType.WellFormedTable tables.matchLength

/-- Executable form of `Tables.WellFormed`. -/
def Tables.isWellFormed (tables : Tables) : Bool :=
  literalLengthSymbolType.isWellFormedTable tables.literalLength &&
    offsetSymbolType.isWellFormedTable tables.offset &&
    matchLengthSymbolType.isWellFormedTable tables.matchLength

/-- The checker decides `SymbolType.WellFormedTable`. -/
theorem SymbolType.isWellFormedTable_iff
    (symbolType : SymbolType) (table : Fse.Table) :
    symbolType.isWellFormedTable table = true ↔
      symbolType.WellFormedTable table := by
  cases table <;>
    simp only [SymbolType.isWellFormedTable,
      SymbolType.WellFormedTable, Bool.and_eq_true,
      Array.all_eq_true, Fse.Table.isWellFormed_iff,
      decide_eq_true_eq]

/-- The checker decides `Tables.WellFormed`. -/
theorem Tables.isWellFormed_iff (tables : Tables) :
    tables.isWellFormed = true ↔ tables.WellFormed := by
  simp only [Tables.isWellFormed, Tables.WellFormed, Bool.and_eq_true,
    SymbolType.isWellFormedTable_iff, and_assoc]


/-- One symbol type's compression mode (RFC 8878 §3.1.1.3.2.1):
the two-bit field in the sequences-section header. -/
inductive CompressionMode where
  | predefined
  | rle
  | fseCompressed
  | repeat
  deriving Repr, DecidableEq, BEq, Inhabited


/-- Resolve one symbol type's compression mode to a table.

Symbol compression modes are RFC 8878 §3.1.1.3.2.1: `Predefined_Mode`
(0) uses that symbol type's default distribution, `RLE_Mode` (1)
is a one-byte symbol value, `FSE_Compressed_Mode` (2) carries a
table description, and `Repeat_Mode` (3) reuses the table from the
previous block (or a dictionary). Repeat mode with nothing to
repeat is corruption. -/
def resolveTable (mode : CompressionMode) (symbolType : SymbolType)
    (prev : Option Fse.Table)
    (cursor : Cursor) : DecodeResult (Fse.Table × Cursor) := do
  match mode with
  | .predefined =>
    -- `Predefined_Mode`: use the default distribution, with
    -- no table description present.
    return (symbolType.predefined, cursor)
  | .rle =>
    -- `RLE_Mode`: one byte holding the symbol.
    let (byte, cursor) ← (cursor.readByte)
    if byte.toNat > symbolType.maxSymbol then
      throw .symbolOutOfRange
    return (.rle byte.toNat, cursor)
  | .fseCompressed =>
    -- `FSE_Compressed_Mode`: a table description in §4.1.1
    -- follows.
    let fwd : ForwardBits :=
      { bytes := cursor.rest, bitPos := 0, stream := .sequences }
    let (table, fwd) ← Fse.decodeTable fwd symbolType.maxAccuracyLog
      symbolType.maxSymbol
    let cursor ← (cursor.skip fwd.bytesConsumed)
    return (table, cursor)
  | .repeat =>
    -- `Repeat_Mode`: reuse the previous table.
    match prev with
    | some table => return (table, cursor)
    | none => throw .missingPreviousTable

/-- Decode the `sequenceCount` sequences from the section bitstream.

Sequence decoding order is RFC 8878 §3.1.1.3.2.1.2: the initial
states are read in literal-length, offset, match-length order;
each sequence then reads its raw bits in offset, match-length,
literal-length order; and, unless it is the last sequence, the
states update in literal-length, match-length, offset order. At
the end the bitstream must be entirely consumed.

The offset code itself says how many raw bits follow it
(§3.1.1.3.2.1.1): `Offset_Value = (1 << Offset_Code) + raw bits`. -/
def decodeSequences (literalLengthTable offsetTable matchLengthTable : Fse.Table) (r : BackwardBits)
    (sequenceCount : Nat) : DecodeResult (Array Sequence) := do
  let (literalLengthState, r) ← (literalLengthTable.initState r)
  let (offsetState, r) ← (offsetTable.initState r)
  let (matchLengthState, r) ← (matchLengthTable.initState r)
  let mut literalLengthState := literalLengthState
  let mut offsetState := offsetState
  let mut matchLengthState := matchLengthState
  let mut r := r
  let mut seqs : Array Sequence := Array.mkEmpty sequenceCount
  for i in [0:sequenceCount] do
    -- Each table's entry for the current state is fetched once:
    -- it gives this sequence's code, and the `baseline`/`numBits`
    -- the state update below needs after the raw bits are read.
    let literalLengthEntry ← (literalLengthTable.entry literalLengthState)
    let offsetEntry ← (offsetTable.entry offsetState)
    let matchLengthEntry ← (matchLengthTable.entry matchLengthState)
    let literalLengthInfo ← (literalLengthCodeInfo literalLengthEntry.symbol)
    let matchLengthInfo ← (matchLengthCodeInfo matchLengthEntry.symbol)
    -- Raw bits in order: Offset, Match_Length, Literals_Length.
    let (offsetExtra, r') ← (r.readValue offsetEntry.symbol)
    r := r'
    let (matchLengthExtra, r') ← (r.readValue matchLengthInfo.bitCount)
    r := r'
    let (literalLengthExtra, r') ← (r.readValue literalLengthInfo.bitCount)
    r := r'
    seqs := seqs.push { literalLength := literalLengthInfo.baseline + literalLengthExtra,
                        offsetValue := (1 <<< offsetEntry.symbol) + offsetExtra,
                        matchLength := matchLengthInfo.baseline + matchLengthExtra }
    -- Update the states, unless this was the last sequence.
    if i + 1 < sequenceCount then
      (literalLengthState, r) ← literalLengthEntry.updateState r
      (matchLengthState, r) ← matchLengthEntry.updateState r
      (offsetState, r) ← offsetEntry.updateState r
  if !r.isExhausted then
    throw (.streamNotConsumed .sequences)
  return seqs

/-- Decode a whole sequences section (the bytes after the literals
section inside a compressed block).

The sequences-section header is RFC 8878 §3.1.1.3.2.1:
`Number_of_Sequences` uses 1-3 bytes depending on its first byte.
If it is zero there are no sequences, the section stops
immediately, tables used in Repeat_Mode are not updated, and the
block's decompressed content is defined solely by the literals
section. Otherwise a modes byte follows, then the three tables
in literals-length, offset, match-length order, then the
bitstream. Returns the sequences and the tables to carry into
the next block. -/
def decodeSequencesSection (prev : Option Tables)
    (bytes : ByteArray) :
    DecodeResult (Array Sequence × Option Tables) := do
  let cursor : Cursor := { bytes, pos := 0 }
  let (firstByte, cursor) ← (cursor.readByte)
  let firstByte := firstByte.toNat
  -- `Number_of_Sequences` encoding, by first byte:
  -- below 128 it is the count; below 255 it is a 2-byte form;
  -- 255 starts the 3-byte form.
  let (sequenceCount, cursor) ←
    if firstByte < 128 then pure (firstByte, cursor)
    else if firstByte < 255 then do
      let (secondByte, cursor) ← (cursor.readByte)
      pure ((firstByte - 128) * 256 + secondByte.toNat, cursor)
    else do
      let (secondByte, cursor) ← (cursor.readByte)
      let (thirdByte, cursor) ← (cursor.readByte)
      pure (secondByte.toNat + thirdByte.toNat * 256 + 32512, cursor)
  -- Zero is tested on the decoded count, not the first byte
  -- (§3.1.1.3.2.1, as corrected by Held RFC Errata 9267).
  if sequenceCount == 0 then
    if cursor.atEnd then
      return (#[], prev)
    throw (.streamNotConsumed .sequences)
  let (modes, cursor) ← (cursor.readByte)
  let modes := modes.toNat
  -- The modes byte's low two bits are reserved (§3.1.1.3.2.1).
  if (bitField modes 0 2) != 0 then
    throw .reservedBitSet
  let (prevLiteralLength, prevOffset, prevMatchLength) :=
    match prev with
    | some tables =>
      (some tables.literalLength, some tables.offset,
        some tables.matchLength)
    | none => (none, none, none)
  -- Modes, in field order (§3.1.1.3.2.1): literal lengths in
  -- bits 7-6, offsets in bits 5-4, match lengths in bits 3-2.
  let (literalLengthTable, cursor) ←
    resolveTable (CompressionMode.ofNat (bitField modes 6 2)) literalLengthSymbolType
      prevLiteralLength cursor
  let (offsetTable, cursor) ←
    resolveTable (CompressionMode.ofNat (bitField modes 4 2)) offsetSymbolType prevOffset
      cursor
  let (matchLengthTable, cursor) ←
    resolveTable (CompressionMode.ofNat (bitField modes 2 2)) matchLengthSymbolType
      prevMatchLength cursor
  let reader ← BackwardBits.fromBytes .sequences cursor.rest
  let seqs ← decodeSequences literalLengthTable offsetTable matchLengthTable reader sequenceCount
  return (seqs, some ⟨literalLengthTable, offsetTable,
    matchLengthTable⟩)

end Zstd.Sequences
