/-
# FSE

FSE decoding (RFC 8878 §4.1) uses a power-of-two decoding table;
each state indexes a row with a symbol, a bit count, and a
baseline. The initial state is read as an `Accuracy_Log`-bit
little-endian value, and each next state is the row's baseline
plus the next `Num_Bits`-bit little-endian value. Table
descriptions are §4.1.1.

This module builds those tables from normalized distributions and
runs the state machine. The predefined distributions for sequence
decoding are at the bottom (RFC 8878 §3.1.1.3.2.2).
-/

import Zstd.Basic
import Zstd.Bits

namespace Zstd.Fse

open Zstd.Bits

/-- One decoding-table row, indexed by state: the symbol it decodes
to, how many bits the next state consumes, and the base it starts
from. -/
structure Entry where
  symbol : Nat
  numBits : Nat
  baseline : Nat
  deriving Repr, DecidableEq, Inhabited

/-- An FSE decoding table (RFC 8878 §4.1). `rle` is the
degenerate one-symbol table from `RLE_Mode` (§3.1.1.3.2.1): it
always yields its symbol and consumes no bits. -/
inductive Table where
  | normal (accuracyLog : Nat) (entries : Array Entry)
  | rle (symbol : Nat)
  deriving Repr, Inhabited

def Table.accuracyLog : Table → Nat
  | .normal log _ => log
  | .rle _ => 0

/-- The entry for a state. A state outside the table is
`.impossible`: states are produced from this table's accuracy
log and entries, so a well-formed table covers every state that
can arise. -/
def Table.entry (t : Table) (state : Nat) : DecodeResult Entry :=
  match t with
  | .rle s =>
    -- An `RLE_Mode` table: always this symbol.
    .ok { symbol := s, numBits := 0, baseline := 0 }
  | .normal _ entries =>
    -- A built table: the state indexes its row.
    match entries[state]? with
    | some entry => .ok entry
    | none => .error .impossible

/-- The largest accuracy log a well-formed table may use.
Table descriptions in frames cap this far lower (9 for sequence
tables, §3.1.1.3.2.1); 57 is the bound `Table.WellFormed`
imposes on tables supplied by hand, such as a dictionary's. -/
def maxAccuracyLog : Nat := 57

/-- The smallest accuracy log a table description can encode:
the encoding adds 5 to its 4-bit field (§4.1.1). -/
def minAccuracyLog : Nat := 5

/-- A table the decoders can run without hitting `.impossible`:
an `.rle` symbol is a byte, and a `.normal` table has one entry
per state, each reading at most `accuracyLog` bits (at most 57,
so a state update's bit read always fits) and producing a next
state inside the table. Tables built by `buildTable` from a
checked distribution have it; `Dictionary.checked`
checks it for tables built by hand. -/
def Table.WellFormed : Table → Prop
  | .rle symbol => symbol ≤ maxSymbolValue
  | .normal accuracyLog entries =>
    accuracyLog ≤ maxAccuracyLog ∧ entries.size = 2 ^ accuracyLog ∧
      ∀ i (hi : i < entries.size),
        entries[i].numBits ≤ accuracyLog ∧
          entries[i].baseline + (2 ^ entries[i].numBits - 1) <
            entries.size

/-- Executable form of `Table.WellFormed`: the same conditions,
checked entry by entry. -/
def Table.isWellFormed : Table → Bool
  | .rle symbol => symbol ≤ maxSymbolValue
  | .normal accuracyLog entries =>
    accuracyLog ≤ maxAccuracyLog && entries.size == 2 ^ accuracyLog &&
      entries.all (fun e => e.numBits ≤ accuracyLog &&
        e.baseline + (2 ^ e.numBits - 1) < entries.size)

/-- The checker decides `Table.WellFormed`. -/
theorem Table.isWellFormed_iff (table : Table) :
    table.isWellFormed = true ↔ table.WellFormed := by
  cases table <;>
    simp only [Table.isWellFormed, Table.WellFormed, Bool.and_eq_true,
      Array.all_eq_true, beq_iff_eq, decide_eq_true_eq, and_assoc]


/-- Index of the highest set bit (`Nat.log2` for positive values). -/
def highestBit (n : Nat) : Nat := Nat.log2 n

/-- Count probability points in a distribution. A probability of
`-1` ("less than 1") counts as one point (RFC 8878 §4.1.1). -/
def probPoints (freqs : List Int) : Nat := Id.run do
  let mut total := 0
  for f in freqs do
    total := total + f.natAbs
  return total

/-- Build a decoding table from a normalized distribution.

Table construction is RFC 8878 §4.1.1: the table has
`1 << Accuracy_Log` rows. Less-than-1 probabilities (the `-1`
values) take single rows from the end of the table, retreating;
the remaining symbols are then spread in natural order, each
getting as many rows as its probability, by the modular step
`position += (Table_Size >> 1) + (Table_Size >> 3) + 3` masked
to the table size and skipping occupied rows. The table is
exactly filled.

After placement, each symbol's rows are visited in state order with
a per-symbol counter starting at its probability: a row whose
counter value is `c` gets `Num_Bits = Accuracy_Log - (highest bit of
c)` and `Baseline = (c << Num_Bits) - Table_Size`. -/
def buildTable (freqs : List Int) (accuracyLog : Nat) :
    DecodeResult Table := do
  -- FSE tables are described with `Accuracy_Log` at least 5: the
  -- table-description encoding adds 5 to its 4-bit field
  -- (§4.1.1), and the predefined tables use 5 or 6
  -- (§3.1.1.3.2.2). Below that,
  -- the spread step is not guaranteed to visit every row, so a
  -- table cannot be filled reliably.
  if accuracyLog < minAccuracyLog then throw .badDistribution
  let size := 2 ^ accuracyLog
  -- The distribution must exactly fill the table, with at least two
  -- present symbols (§4.1.1).
  if probPoints freqs != size then throw .badDistribution
  if freqs.countP (· != 0) < 2 then throw .badDistribution
  if freqs.any (fun f => f < -1 || f > size) then throw .badDistribution
  let numSymbs := freqs.length
  -- The less-than-1 symbols take single rows from the end.
  let mut cells : Array (Option Nat) := Array.replicate size none
  let mut highThreshold := size
  for (f, s) in freqs.zipIdx do
    if f == -1 then
      highThreshold := highThreshold - 1
      cells ← cells.setOrImpossible highThreshold (some s)
  -- Spread the remaining symbols by the modular step, skipping rows
  -- already occupied from the end of the table. The step is odd and
  -- the size a power of two, so stepping from 0 visits every row
  -- exactly once; the rows to fill are that visit order with the
  -- occupied tail removed.
  let step := size / 2 + size / 8 + 3
  let mask := size - 1
  let mut positions : List Nat :=
    ((List.range size).map (fun k => (k * step) &&& mask)).filter
      (fun pos => pos < highThreshold)
  for (f, s) in freqs.zipIdx do
    if f > 0 then
      for _ in List.range f.toNat do
        match positions with
        | [] => throw .impossible
        | pos :: rest =>
          cells ← cells.setOrImpossible pos (some s)
          positions := rest
  -- The spread must fill every free row exactly: the `probPoints`
  -- check above fixed the counts, so a leftover row cannot occur.
  if !positions.isEmpty then throw .impossible
  -- Baselines, in state order, from per-symbol counters.
  let mut counters : Array Nat := (freqs.map
    (fun f => if f == -1 then 1 else f.toNat)).toArray
  let mut entries : List Entry := []
  for i in List.range size do
    match cells[i]? with
    | some (some sym) =>
      match counters[sym]? with
      | some next =>
        counters ← counters.setOrImpossible sym (next + 1)
        let numBits := accuracyLog - highestBit next
        let baseline := (next <<< numBits) - size
        entries := { symbol := sym, numBits, baseline } :: entries
      | none => throw .impossible
    | _ => throw .impossible
  return (.normal accuracyLog entries.reverse.toArray)

/-- Read one symbol probability from a table description
(RFC 8878 §4.1.1, Table 20).

`remaining` is the (positive) number of probability points left.
Values run to `remaining + 1`, since 0 encodes probability -1, so
a field has `highestBit (remaining + 1) + 1` bits and small values
use one fewer. The low `bits - 1` bits decide whether the last
bit is needed: below `threshold` they're the whole value,
otherwise that bit follows and `threshold` comes off a top-half
value. The probability is the value minus 1, as the RFC gives
it: "P = Value - 1". Reading the low part first lets a
description end at a byte boundary: the RFC says "Small values
use 1 fewer bit" and, of a finished description, "The bitstream
consumes a round number of bytes. Any remaining bit within the
last byte is simply unused." -/
def readProbability (reader : ForwardBits) (remaining : Nat) :
    DecodeResult (Int × ForwardBits) := do
  let bits := highestBit (remaining + 1) + 1
  let lowerMask := (1 <<< (bits - 1)) - 1
  let threshold := (1 <<< bits) - 1 - (remaining + 1)
  let (low, reader) ← reader.readBits (bits - 1)
  if low < threshold then
    -- Small value: the low part is the whole field.
    return ((low : Int) - 1, reader)
  else
    -- The value needs its top bit. That bit follows the low part
    -- in the little-endian stream.
    let (extra, reader) ← reader.readBits 1
    let value := low + (extra <<< (bits - 1))
    let value := if value > lowerMask then value - threshold else value
    return ((value : Int) - 1, reader)

/-- Read a table description and build the table.

FSE table descriptions are RFC 8878 §4.1.1. The description is a
forward, little-endian bit stream whose first four bits give
`Accuracy_Log = low4Bits + 5`. It describes the probabilities of
all symbols from 0 to the last present one, in natural order,
normalized to a total of `1 << Accuracy_Log`, with at least two
symbols having non-zero probability. Probability is decoded as
`Value - 1`, so Value 1 describes probability 0 and Value 0
describes the special probability -1. A probability of 0 is
followed by a 2-bit repeat flag giving how many zero
probabilities follow, and another flag follows while each flag
reads 3. Decoding is complete when the cumulative probability
reaches `1 << Accuracy_Log`, and the description consumes a
whole number of bytes.

The returned reader's `bytesConsumed` says how many input bytes the
description used. `maxSymbol` bounds the alphabet: a non-zero
probability outside it is corruption. `maxAccuracyLog` is the
call-site cap (§3.1.1.3.2.1 for sequence tables, §4.2.1.2 for
Huffman weights). -/
def decodeTable (reader : ForwardBits) (maxAccuracyLog maxSymbol : Nat) :
    DecodeResult (Table × ForwardBits) := do
  let (low4, reader') ← (reader.readBits 4)
  let mut reader := reader'
  let accuracyLog := low4 + 5
  if accuracyLog > maxAccuracyLog then
    throw .accuracyLogTooLarge
  let mut remaining : Int := 2 ^ accuracyLog
  let mut symb := 0
  let mut freqs : List Int := []
  -- Each pass consumes at least one symbol and `symb` is checked
  -- against `maxSymbol`, so `maxSymbol + 2` passes bound the loop.
  for _ in [0:(maxSymbol + 2)] do
    if remaining > 0 then
      if symb > maxSymbol then
        throw .symbolOutOfRange
      -- The points that remain decide the field width, and small
      -- values use one fewer bit (`readProbability`).
      let (proba, reader') ← readProbability reader remaining.toNat
      reader := reader'
      freqs := freqs ++ [proba]
      symb := symb + 1
      remaining := remaining - proba.natAbs
      if proba == 0 then
        -- A run of zero probabilities, counted by 2-bit repeat
        -- flags. Each flag read consumes 2 bits of the
        -- reader, so the run is bounded by the reader's total bits.
        let mut rep := 3
        for _ in [0:(reader.totalBits + 1)] do
          if rep != 3 then
            break
          (rep, reader) ← (reader.readBits 2)
          for _ in [0:rep] do
            freqs := freqs ++ [0]
            symb := symb + 1
        if rep == 3 then
          -- Each pass consumed 2 bits, so `r.totalBits + 1` passes
          -- with every flag equal to 3 would need more bits than
          -- the reader holds; a read must have failed first.
          throw .impossible
  if remaining > 0 then
    -- Each pass with `remaining > 0` consumes a symbol, and the
    -- pass that would start with `symb > maxSymbol` throws, so
    -- `maxSymbol + 2` passes cannot all leave `remaining > 0`.
    throw .impossible
  let table ← buildTable freqs accuracyLog
  return (table, reader)

/-- Initial state (RFC 8878 §4.1): read `Accuracy_Log` bits from
the stream as a little-endian value. -/
def Table.initState (table : Table) (r : BackwardBits) :
    DecodeResult (Nat × BackwardBits) :=
  match table with
  | .rle _ =>
    -- An RLE table has no state to read.
    .ok (0, r)
  | .normal log _ => r.readValue log

/-- Advance one state from the entry already fetched for it: the
next state is the entry's baseline plus the raw `numBits` bits
that follow (RFC 8878 §4.1). -/
@[always_inline]
def Entry.updateState (entry : Entry) (r : BackwardBits) :
    DecodeResult (Nat × BackwardBits) := do
  if r.remaining < entry.numBits then
    .error (.streamTruncated r.stream)
  else
    let value := r.peekValue entry.numBits
    .ok (entry.baseline + value, r.consume entry.numBits)

/-- Decode the 2-interleaved-state stream used for Huffman weights.

This is the FSE-compressed weights mode of RFC 8878 §4.2.1.2,
with its two-state interleaving: `State1` encodes
the even-indexed symbols, `State2` the odd-indexed ones; `State1`
is initialized first, then `State2`, and they take turns decoding
one symbol and updating their state. If updating a state would
require more bits than remain, the extra bits are assumed to be 0;
the symbols for each of the final states are then decoded and the
process is complete. Producing more than the maximum number of
decoded weights (255) is corruption. -/
def Table.decodeInterleaved2 (table : Table) (r : BackwardBits) (maxSymbols : Nat) :
    DecodeResult (List UInt8) := do
  let (state1, r) ← (table.initState r)
  let (state2, r) ← (table.initState r)
  let mut state1 := state1
  let mut state2 := state2
  let mut r := r
  let mut out : List UInt8 := []
  -- Each pass emits at least one symbol and the count is capped by
  -- `maxSymbols`, which bounds the passes (bounded `for`, as in
  -- `Frame.decodeBlocks`).
  for _ in [0:(maxSymbols + 2)] do
    if out.length >= maxSymbols then
      throw .tooManySymbols
    -- State 1's symbol, then its (possibly zero-padded) update.
    let entry1 ← table.entry state1
    let over1 := entry1.numBits > r.remaining
    let (value, r') ← r.readValuePad entry1.numBits
    r := r'
    let next1 := entry1.baseline + value
    out := out ++ [entry1.symbol.toUInt8]
    if over1 then
      -- The stream is exhausted: emit state 2's final symbol and stop.
      -- That final symbol counts against the weight cap too.
      if out.length >= maxSymbols then
        throw .tooManySymbols
      let entry2 ← table.entry state2
      return out ++ [entry2.symbol.toUInt8]
    -- State 2's symbol and update, likewise.
    let entry2 ← table.entry state2
    let over2 := entry2.numBits > r.remaining
    let (value, r') ← r.readValuePad entry2.numBits
    r := r'
    let next2 := entry2.baseline + value
    if out.length >= maxSymbols then
      throw .tooManySymbols
    out := out ++ [entry2.symbol.toUInt8]
    if over2 then
      if out.length >= maxSymbols then
        throw .tooManySymbols
      let nextEntry ← table.entry next1
      return out ++ [nextEntry.symbol.toUInt8]
    state1 := next1
    state2 := next2
  -- Each pass emits two symbols and the pass starting with
  -- `out.length >= maxSymbols` throws, so `maxSymbols + 2`
  -- passes cannot complete without returning or throwing.
  throw .impossible

/-- Predefined distributions (RFC 8878 §3.1.1.3.2.2). The
literals-length table (§3.1.1.3.2.2.1) uses an accuracy log
of 6 bits (64 states). -/
def literalLengthFreqs : List Int :=
  [4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
   2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
   -1, -1, -1, -1]

/-- The match-length table (§3.1.1.3.2.2.2): accuracy log
6 bits (64 states). -/
def matchLengthFreqs : List Int :=
  [1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
   1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
   1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
   -1, -1, -1, -1, -1, -1, -1]

/-- The offset-code table (§3.1.1.3.2.2.3): accuracy log
5 bits (32 states). -/
def offsetFreqs : List Int :=
  [1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
   1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1]

/-- Build the table for a predefined distribution. The fallback is
unreachable for the spec's own tables: the three
`*Predefined_accuracyLog` theorems below prove it by computation. -/
def predefinedTable (frequencies : List Int) (accuracyLog : Nat) : Table :=
  match buildTable frequencies accuracyLog with
  | .ok table => table
  | .error _ => .rle 0

def literalLengthPredefined : Table := predefinedTable literalLengthFreqs 6
def matchLengthPredefined : Table := predefinedTable matchLengthFreqs 6
def offsetPredefined : Table := predefinedTable offsetFreqs 5

/-- The literal-length predefined table really is the 6-bit table:
had `buildTable` failed, `predefinedTable` would have fallen back
to `.rle 0`, whose accuracy log is 0. -/
theorem literalLengthPredefined_accuracyLog :
    literalLengthPredefined.accuracyLog = 6 := rfl

/-- The match-length predefined table really is the 6-bit table
(same fallback argument as above). -/
theorem matchLengthPredefined_accuracyLog :
    matchLengthPredefined.accuracyLog = 6 := rfl

/-- The offset predefined table really is the 5-bit table
(same fallback argument as above). -/
theorem offsetPredefined_accuracyLog :
    offsetPredefined.accuracyLog = 5 := rfl

end Zstd.Fse
