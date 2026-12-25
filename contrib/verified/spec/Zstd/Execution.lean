/-
# Sequence execution

Sequence execution is RFC 8878 §3.1.1.4: copy the sequence's
literals to the output, then copy its match from already decoded
data at the resolved offset. Repeat offsets are §3.1.1.5. The
upstream format document later clarified that offsets equal to
`Window_Size` are allowed and that the dictionary is dropped
once `Window_Size` bytes have been decoded
(`zstd_compression_format.md` v0.4.8, `Version changes` entry
0.4.6); the offset/dictionary rules below follow that normative
clarification where it differs from RFC 8878.
-/

import Zstd.Basic
import Zstd.History
import Zstd.Sequences

namespace Zstd.Execution

/-- Repeat-offset history, most recent first. The starting
history is 1, 4, 8 (RFC 8878 §3.1.1.5), unless a dictionary
supplies it instead. -/

structure Reps where
  repeatOffset1 : Nat := 1
  repeatOffset2 : Nat := 4
  repeatOffset3 : Nat := 8
  deriving Repr, DecidableEq, Inhabited

/-- Resolve a sequence's offset and update the repeat history.

Repeat offsets follow RFC 8878 §3.1.1.5, including the
zero-literals shift and the `Repeated_Offset1 - 1` case at
`offset_value = 3` (Table 18 there is as corrected by
RFC Errata 6442). The used
offset becomes the new `Repeated_Offset1`: non-repeat offsets
push the old history back, and repeat offsets rotate the
selected value to the front. -/
def resolveOffset (reps : Reps) (literalLength offsetValue : Nat) :
    DecodeResult (Nat × Reps) := do
  -- Offset values start at 1 (§§3.1.1.4, 3.1.1.3.2.1.1).
  if offsetValue == 0 then
    throw .offsetValueZero
  if offsetValue > 3 then
    -- A plain offset: `offset = Offset_Value - 3` (§3.1.1.4). It
    -- becomes the new most-recent repeat offset (§3.1.1.5).
    let offset := offsetValue - 3
    return (offset, { repeatOffset1 := offset, repeatOffset2 := reps.repeatOffset1, repeatOffset3 := reps.repeatOffset2 })
  -- Repeat code: values 1-3 select a repeat offset,
  -- shifted by one when this sequence has no literals.
  let idx := offsetValue - 1 + (if literalLength == 0 then 1 else 0)
  match idx with
  | 0 =>
    -- `Repeated_Offset1`, already most recent.
    return (reps.repeatOffset1, reps)
  | 1 =>
    -- `Repeated_Offset2`, rotated to the front.
    return (reps.repeatOffset2, { repeatOffset1 := reps.repeatOffset2, repeatOffset2 := reps.repeatOffset1, repeatOffset3 := reps.repeatOffset3 })
  | 2 =>
    -- `Repeated_Offset3`, rotated to the front.
    return (reps.repeatOffset3, { repeatOffset1 := reps.repeatOffset3, repeatOffset2 := reps.repeatOffset1, repeatOffset3 := reps.repeatOffset2 })
  | _ =>
    -- `value = 3` with no literals: `Repeated_Offset1 - 1`.
    if reps.repeatOffset1 == 0 || reps.repeatOffset1 - 1 == 0 then
      throw .repeatOffsetUnderflow
    let offset := reps.repeatOffset1 - 1
    return (offset, { repeatOffset1 := offset, repeatOffset2 := reps.repeatOffset1, repeatOffset3 := reps.repeatOffset2 })

/-- Check one resolved offset. `retainedSize` and
`decodedSize` include what the block has produced up to the
match, this sequence's literals included. Zero fails first,
since an offset counts back from the current end. An offset
past `retainedSize` fails in both modes. Strict mode also rejects
an offset past `Window_Size` once at least a window of bytes
precede the match (RFC 8878 §3.1.1.4, §5; upstream v0.4.8
entry 0.4.6); below a window such an offset can only reach
the dictionary. Non-strict mode makes no window test, as in
the C executor. -/
def checkOffset (cfg : DecoderConfig)
    (offset windowSize retainedSize decodedSize : Nat) :
    DecodeResult Unit := do
  if offset == 0 then
    throw .offsetZero
  if retainedSize < offset then
    throw .offsetTooLarge
  if cfg.strict && windowSize < offset &&
      windowSize <= decodedSize then
    throw .offsetBeyondWindow

/-- One match-byte lookup: `offset` back from the current end,
which is the block's own output first and the retained history
before it. An overlapping match therefore repeats bytes it has
just written. -/
@[inline] def matchByte? (history : History)
    (output : Array UInt8) (offset : Nat) : Option UInt8 :=
  if offset ≤ output.size then
    output[output.size - offset]?
  else
    history.byteFromEnd? (offset - output.size)

/-- Execute all sequences of one block against `history`
(see `History.forBlock`), then append any literals left over
after the last sequence. `limit` bounds the block's output as
it grows. Returns the output and the updated repeat offsets. -/
def executeSequences (cfg : DecoderConfig) (windowSize limit : Nat)
    (history : History)
    (literals : ByteArray) (seqs : Array Sequences.Sequence)
    (reps : Reps) : DecodeResult (Array UInt8 × Reps) := do
  -- The per-sequence steps are inlined: passing the growing
  -- output through a helper per sequence is prohibitively slow.
  let mut output : Array UInt8 := #[]
  let mut litPos := 0
  let mut reps := reps
  for seq in seqs do
    -- Step 1: copy this sequence's literals.
    if litPos + seq.literalLength > literals.size then
      throw .literalsOverrun
    if output.size + seq.literalLength > limit then
      throw .decompressedBlockTooLarge
    output := output ++
      (literals.extract litPos (litPos + seq.literalLength)).data
    litPos := litPos + seq.literalLength
    -- Step 2: resolve the offset, repeat codes included.
    let (offset, reps') ←
      resolveOffset reps seq.literalLength seq.offsetValue
    reps := reps'
    -- Step 3: check the offset. Retained size and decoded size
    -- both count this block's literals, which are already in
    -- `output`.
    checkOffset cfg offset windowSize
      (history.size + output.size)
      (history.decodedSize + output.size)
    -- Step 4: copy the match byte by byte; each byte is
    -- `offset` back from the current end, so an overlapping
    -- match repeats bytes it has just written.
    if output.size + seq.matchLength > limit then
      throw .decompressedBlockTooLarge
    for _ in [0:seq.matchLength] do
      let byteOpt := matchByte? history output offset
      let some byte := byteOpt | throw .impossible
      output := output.push byte
  -- Any literals after the last sequence are appended (§3.1.1.3.2).
  if output.size + (literals.size - litPos) > limit then
    throw .decompressedBlockTooLarge
  output := output ++ (literals.extract litPos literals.size).data
  return (output, reps)

end Zstd.Execution
