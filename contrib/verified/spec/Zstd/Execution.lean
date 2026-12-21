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

/-- Check one resolved offset against the external history
before the prefix. The history is converted to the sized,
tagged `OffsetContext` here, so the `offsetAllowed` policy
still only sees sizes.

Offsets into decoded data must not exceed `Window_Size`
(RFC 8878 §3.1.1.4 says smaller than `Window_Size`; equality
is upstream v0.4.8 entry 0.4.6). Dictionary content is addressable while
fewer than `Window_Size` bytes have been decoded in the frame;
once that point is reached the dictionary is dropped
(RFC 8878 §5, as clarified by upstream v0.4.8 entry
0.4.6).

The dictionary rule is the `prefixSize < windowSize` branch
below: while the dictionary is still active — its last byte
still within the window, i.e. fewer than `windowSize` bytes of
prefix — a match into it is allowed by the spec without
consulting the policy. Once the prefix reaches `windowSize`,
the spec drops the dictionary; whether matches into it are
allowed anyway is left to the `offsetAllowed` policy, which
sees the dictionary still tagged as `dictionary` (along with
`blockStartSize`, so it can make the decision at block
granularity, as the optimized decoder does). Round-buffer
history gets no exemption at any point.

Anything beyond that is not in RFC 8878: it is the
`offsetAllowed` policy band (a deliberate divergence from
RFC 8878), decided per offset by the decoder configuration,
and bounded by the addressable history
(`prefixSize + external.size`). -/
def checkOffset (cfg : DecoderConfig) (externalHistory : ExternalHistory)
    (offset windowSize prefixSize blockStartSize : Nat) :
    DecodeResult Unit := do
  let external := externalHistory.externalSize
  let totalHistory := prefixSize + external.size
  if offset <= windowSize then
    -- Within the window: only the history bounds it.
    if offset > totalHistory then
      throw .offsetTooLarge
    return
  if offset > totalHistory then
    throw .offsetTooLarge
  -- Beyond the window: the dictionary rule, while the
  -- dictionary is still active. The offset must actually reach
  -- back into the dictionary (past the prefix).
  if prefixSize < windowSize && prefixSize < offset &&
      offset <= prefixSize + external.dictSize then
    return
  if !cfg.offsetAllowed
      { offset, windowSize, prefixSize, blockStartSize, external } then
    throw .offsetBeyondWindow

/-- Execute all sequences of one block, then append any literals
left over after the last sequence.

* `prefixHistory` is the frame output before this block.
* `externalHistory` is the history before that `prefixHistory`: dictionary
  content (addressable only while fewer than `windowSize`
  bytes have been decoded in this frame, per upstream v0.4.8
  entry 0.4.6; RFC 8878 §5 says up to `Window_Size`, and
  past that only as the `offsetAllowed` policy decides), or
  round-buffer history (older decoded output, at whatever length
  the caller holds — bounds on it are enforced per offset, not
  by truncating it here).
* `blockMax` is the block's `Block_Maximum_Size`: the output is
  checked against it as it grows (per sequence, before copying
  literals or a match), so a block cannot grow its output far
  past the maximum before being rejected.
* Returns the block's output bytes and the updated repeat history.
-/
def executeSequences (cfg : DecoderConfig) (windowSize : Nat)
    (blockMax : Nat)
    (externalHistory : ExternalHistory) (prefixHistory : ByteArray)
    (literals : ByteArray) (seqs : Array Sequences.Sequence)
    (reps : Reps) : DecodeResult (Array UInt8 × Reps) := do
  -- The per-sequence steps are inlined: passing the growing
  -- output through a helper per sequence is prohibitively slow.
  let externalData := externalHistory.bytes.data
  let prefixData := prefixHistory.data
  let mut output : Array UInt8 := #[]
  let mut litPos := 0
  let mut reps := reps
  for seq in seqs do
    -- Step 1: copy this sequence's literals.
    if litPos + seq.literalLength > literals.size then
      throw .literalsOverrun
    if output.size + seq.literalLength > blockMax then
      throw .decompressedBlockTooLarge
    output := output ++
      (literals.extract litPos (litPos + seq.literalLength)).data
    litPos := litPos + seq.literalLength
    -- Step 2: resolve the offset, repeat codes included.
    let (offset, reps') ←
      resolveOffset reps seq.literalLength seq.offsetValue
    reps := reps'
    if offset == 0 then
      throw .offsetZero
    -- Step 3: check the offset against the history.
    checkOffset cfg externalHistory offset windowSize
      (prefixHistory.size + output.size) prefixHistory.size
    -- Step 4: copy the match byte by byte; each byte
    -- is `offset` back from the current end, so an overlapping
    -- match repeats bytes it has just written.
    if output.size + seq.matchLength > blockMax then
      throw .decompressedBlockTooLarge
    for _ in [0:seq.matchLength] do
      let byteOpt :=
        if offset <= output.size then
          output[output.size - offset]?
        else if offset <= output.size + prefixData.size then
          prefixData[prefixData.size - (offset - output.size)]?
        else
          externalData[externalData.size -
            (offset - output.size - prefixData.size)]?
      let some byte := byteOpt | throw .impossible
      output := output.push byte
  -- Any literals after the last sequence are appended (§3.1.1.3.2).
  if output.size + (literals.size - litPos) > blockMax then
    throw .decompressedBlockTooLarge
  output := output ++ (literals.extract litPos literals.size).data
  return (output, reps)

end Zstd.Execution
