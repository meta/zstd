/-
# Dictionaries

Dictionary format is RFC 8878 §5; a frame names one by
`Dictionary_ID` (§3.1.1.1.3). A raw-content dictionary is just content with no format
restriction. A formatted dictionary is a 4-byte magic
(`0xEC30A437`, little-endian), a 4-byte dictionary ID, entropy
tables in Huffman, offset-FSE, match-length-FSE, and
literal-length-FSE order, three 4-byte repeat offsets, and then
the content. Each repeat offset is nonzero and no larger than
the content (§5, as tightened by Held RFC Errata 9266).

The upstream format document clarified raw dictionaries after
RFC 8878: raw content dictionaries have no minimum size, and a
dictionary smaller than 8 bytes is always raw content
(`zstd_compression_format.md` v0.4.8, `Version changes` entry
0.4.7). That is the rule used here: anything shorter than 8
bytes, or not starting with the magic, is raw content.
-/

import Zstd.Basic
import Zstd.Bits
import Zstd.Fse
import Zstd.Huffman
import Zstd.Sequences
import Zstd.Execution

namespace Zstd.Dictionary

open Zstd.Bits

/-- The table property the decoders rely on: when a Huffman
table is present it is well-formed (see `Huffman.Table.WellFormed`),
and each sequence table is well-formed for its symbol type (see
`Sequences.Tables.WellFormed`). Every `Dictionary` carries this
property as a field, so a dictionary value is valid by
construction. -/
def WellFormed (huffmanTable : Option Huffman.Table)
    (seqTables : Option Sequences.Tables) : Prop :=
  (∀ t, huffmanTable = some t → t.WellFormed) ∧
    ∀ tables, seqTables = some tables → tables.WellFormed

/-- Executable form of `WellFormed`, built from the per-table
checkers. -/
private def checkTables (huffmanTable : Option Huffman.Table)
    (seqTables : Option Sequences.Tables) : Bool :=
  (match huffmanTable with
    | none => true
    | some table => table.isWellFormed) &&
  (match seqTables with
    | none => true
    | some tables => tables.isWellFormed)

/-- A dictionary (RFC 8878 §5). `id = 0` means no ID (raw
dictionaries). The `wellFormed` field makes every value valid by
construction: tables can only be present with a proof that they
are well-formed. -/
structure Dictionary where
  id : Nat := 0
  content : ByteArray := ⟨#[]⟩
  huffmanTable : Option Huffman.Table := none
  seqTables : Option Sequences.Tables := none
  reps : Execution.Reps := {}
  isFormatted : Bool := false
  wellFormed : WellFormed huffmanTable seqTables

/-- The empty dictionary (no dictionary supplied). -/
def empty : Dictionary where
  wellFormed := by
    refine ⟨?_, ?_⟩
    · intro t ht
      cases ht
    · intro tables ht
      cases ht

instance : Inhabited Dictionary :=
  ⟨empty⟩

/-- A raw-content dictionary: just content, no tables. -/
def raw (content : ByteArray) : Dictionary :=
  { empty with content := content }

/-- Read one dictionary FSE table description (§§5, 4.1.1),
tagged as a dictionary stream for error reporting. -/
private def readFse (cursor : Cursor)
    (symbolType : Sequences.SymbolType) :
    DecodeResult (Fse.Table × Cursor) := do
  let fwd : ForwardBits :=
    { bytes := cursor.rest, bitPos := 0, stream := .dictionary }
  let (table, fwd) ← Fse.decodeTable fwd symbolType.maxAccuracyLog
    symbolType.maxSymbol
  let cursor ← (cursor.skip fwd.bytesConsumed)
  return (table, cursor)

/- The per-table checker reflections live beside their checkers
in Huffman.lean, Fse.lean, and Sequences.lean; only the `Option`
combination is here, below the dictionary itself. -/

/-- The checker decides `WellFormed`: a present table passes
exactly when it is well-formed. -/
private theorem checkTables_iff (huffmanTable : Option Huffman.Table)
    (seqTables : Option Sequences.Tables) :
    checkTables huffmanTable seqTables = true ↔
      WellFormed huffmanTable seqTables := by
  cases huffmanTable <;> cases seqTables <;>
    simp [checkTables, WellFormed, Huffman.Table.isWellFormed_iff,
      Sequences.Tables.isWellFormed_iff]

/-- Build a dictionary from raw fields, checking the tables:
`.badDictionaryTable` when a present table is not well-formed. -/
def checked (id : Nat) (content : ByteArray)
    (huffmanTable : Option Huffman.Table)
    (seqTables : Option Sequences.Tables) (reps : Execution.Reps)
    (isFormatted : Bool) : DecodeResult Dictionary :=
  if h : checkTables huffmanTable seqTables then
    .ok ({ id, content, huffmanTable, seqTables, reps,
            isFormatted, wellFormed :=
              (checkTables_iff huffmanTable seqTables).mp h } :
          Dictionary)
  else
    .error .badDictionaryTable

/-- Parse a dictionary blob. Under `strict = false` a formatted
dictionary's Huffman table may use 12-bit codes. -/
def parseDictionary (cfg : DecoderConfig) (bytes : ByteArray) :
    DecodeResult Dictionary := do
  let cursor : Cursor := { bytes, pos := 0 }
  if bytes.size < 8 then
    -- Always raw content below 8 bytes.
    return raw bytes
  let (magic, cursor) ← (cursor.readUIntLE 4)
  if magic != 0xEC30A437 then
    -- No formatted-dictionary magic: raw content.
    return raw bytes
  -- A formatted dictionary (§5): ID, then entropy tables in
  -- Huffman, offset, match-length, literal-length order, then
  -- three 4-byte repeat offsets, then the content.
  let (dictId, cursor) ← (cursor.readUIntLE 4)
  -- 11-bit Huffman cap (§4.2.1), plus one under
  -- `strict = false` for dictionary tables.
  let (table, cursor) ← Huffman.decodeHeader cursor
    (if cfg.strict then Huffman.frameMaxCodeBits
     else Huffman.frameMaxCodeBits + 1)
  let (offsetTable, cursor) ← readFse cursor Sequences.offsetSymbolType
  let (matchLengthTable, cursor) ← readFse cursor
    Sequences.matchLengthSymbolType
  let (literalLengthTable, cursor) ← readFse cursor
    Sequences.literalLengthSymbolType
  let (repeatOffset1, cursor) ← (cursor.readUIntLE 4)
  let (repeatOffset2, cursor) ← (cursor.readUIntLE 4)
  let (repeatOffset3, cursor) ← (cursor.readUIntLE 4)
  let content := cursor.rest
  -- Stored repeat offsets are nonzero and within the content
  -- (§5, as tightened by Held RFC Errata 9266).
  if [repeatOffset1, repeatOffset2, repeatOffset3].any (fun r => r == 0 || r > content.size) then
    throw .badRecentOffsets
  checked dictId content (some table)
    (some (Sequences.Tables.mk literalLengthTable offsetTable
      matchLengthTable))
    { repeatOffset1 := repeatOffset1, repeatOffset2 := repeatOffset2,
      repeatOffset3 := repeatOffset3 } true

end Zstd.Dictionary
