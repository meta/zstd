/-
# Monotonicity of the parameterized decoder

For the `strict` / `offsetAllowed` parameters, the decoder must
satisfy:

* on valid inputs all decoders agree;
* if the strictest decoder accepts, all decoders accept;
* if the loosest decoder rejects, all decoders reject;
* if a decoder rejects, it matches the strictest decoder.

The configuration order (`Zstd.DecoderConfigLe`, defined next to
`DecoderConfig` in `Basic.lean`) gives each statement its exact
hypothesis. The named configurations fix no window limit, so
they are not the bottom and the top over all window limits. The
acceptance lemmas follow the decoder's own structure. The
configuration enters the multi-frame decoder at the empty-input
check, the optional window check in `Frame.parseHeader`, and
`Execution.checkOffset`. Every loop in the decoder is a `for`
loop, so one relational `forIn` lemma carries the argument
through sequences, blocks, and frames.
-/

import Zstd.Decode
import Zstd.Execution

namespace Zstd.Monotonicity

theorem checkOffset_mono {cfg1 cfg2 : DecoderConfig} (h : Zstd.DecoderConfigLe cfg1 cfg2)
    (externalHistory : ExternalHistory)
    (offset windowSize prefixSize blockStartSize : Nat) :
    Execution.checkOffset cfg1 externalHistory offset windowSize
        prefixSize blockStartSize = .ok () →
    Execution.checkOffset cfg2 externalHistory offset windowSize
        prefixSize blockStartSize = .ok () := by
  intro h1
  by_cases hw : offset <= windowSize
  · by_cases hh : offset >
        prefixSize + externalHistory.externalSize.size
    · simp only [Execution.checkOffset, hw, hh] at h1; cases h1
    · simp [Execution.checkOffset, hw, hh, Except.pure_ok]
  · by_cases hh : offset >
        prefixSize + externalHistory.externalSize.size
    · simp only [Execution.checkOffset, hw, hh] at h1; cases h1
    · by_cases hd : prefixSize < windowSize && prefixSize < offset &&
          offset <= prefixSize + externalHistory.externalSize.dictSize
      · simp [Execution.checkOffset, hw, hh, hd, Except.pure_ok]
      · by_cases ha1 : cfg1.offsetAllowed
            { offset, windowSize, prefixSize, blockStartSize,
              external := externalHistory.externalSize } = true
        · have ha2 : cfg2.offsetAllowed
              { offset, windowSize, prefixSize, blockStartSize,
                external := externalHistory.externalSize } = true :=
              h.2.1 _ ha1
          simp [Execution.checkOffset, hw, hh, hd, ha2, Except.pure_ok]
        · simp only [Execution.checkOffset, hw, hh, hd, ha1] at h1; cases h1

/-- How the outcomes of one loop step relate: both steps must agree
on done-ness, and their states must be related. -/
def StepRel (R : β → β → Prop) (o1 o2 : ForInStep β) : Prop :=
  match o1, o2 with
  | .done s1, .done s2 => R s1 s2
  | .yield s1, .yield s2 => R s1 s2
  | _, _ => False

/-- Relational monotonicity for `List.forIn'.loop`, the function
`for` loops over lists elaborate to. `orig` is the list the loop
started with; it stays fixed while the remaining list shrinks. -/
theorem forIn'_loop_rel {α β : Type}
    (f1 f2 : α → β → DecodeResult (ForInStep β)) (R : β → β → Prop)
    (hstep : ∀ (a : α) (s1 s2 : β), R s1 s2 →
      ∀ out1, f1 a s1 = .ok out1 →
        ∃ out2, f2 a s2 = .ok out2 ∧ StepRel R out1 out2) :
    ∀ (as orig : List α) (prf : ∃ bs, bs ++ as = orig) (init1 init2 : β),
      R init1 init2 →
      ∀ r1, List.forIn'.loop orig (fun a _ b => f1 a b) as init1 prf =
          .ok r1 →
        ∃ r2, List.forIn'.loop orig (fun a _ b => f2 a b) as init2 prf =
          .ok r2 ∧ R r1 r2 := by
  intro as
  induction as with
  | nil =>
    intro orig prf init1 init2 hR r1 h1
    simp only [List.forIn'.loop, Except.pure_ok] at h1
    injection h1 with h1
    subst h1
    exact ⟨init2, by
      simp [List.forIn'.loop, Except.pure_ok], hR⟩
  | cons a as ih =>
    intro orig prf init1 init2 hR r1 h1
    simp only [List.forIn'.loop] at h1
    cases hf1 : f1 a init1 with
    | error e =>
      simp only [hf1, Bind.bind, Except.bind] at h1
      cases h1
    | ok out1 =>
      obtain ⟨out2, hf2, hrel⟩ := hstep a init1 init2 hR out1 hf1
      simp only [hf1, Bind.bind, Except.bind] at h1
      cases out1 with
      | done s1 =>
        cases out2 with
        | yield s2 => cases hrel
        | done s2 =>
          simp only [Except.pure_ok] at h1
          injection h1 with h1
          subst h1
          exact ⟨s2, by
            simp only [List.forIn'.loop, hf2, Bind.bind, Except.bind,
              Except.pure_ok], hrel⟩
      | yield s1 =>
        cases out2 with
        | done s2 => cases hrel
        | yield s2 =>
          obtain ⟨r2, ih2, hR2⟩ := ih orig _ s1 s2 hrel r1 h1
          exact ⟨r2, by
            simp only [List.forIn'.loop, hf2, Bind.bind, Except.bind]
            exact ih2, hR2⟩

/-- Relational `forIn` monotonicity over a list: if every step of
`f1`, started from a state related to `f2`'s, succeeds with a
related outcome, then the whole loops succeed with related final
states. -/
theorem bind_ok_inv {α β : Type} {g : α → DecodeResult β}
    {e : DecodeResult α} {r : β} :
    Except.bind e g = .ok r → ∃ a, e = .ok a ∧ g a = .ok r := by
  intro h
  cases e with
  | error err => simp [Except.bind] at h
  | ok a => exact ⟨a, rfl, by simpa [Except.bind] using h⟩

/-- One sequence's execution, written as a loop step for the
monotonicity proof; `executeSequences_eq` below ties it to
`Execution.executeSequences`. The only configuration use is the
`offsetAllowed` check inside `checkOffset`. -/
def execStep (cfg : DecoderConfig) (windowSize blockMax : Nat)
    (externalHistory : ExternalHistory) (prefixHistory literals : ByteArray)
    (seq : Sequences.Sequence)
    (st : Array UInt8 × Nat × Execution.Reps) :
    DecodeResult (ForInStep (Array UInt8 × Nat × Execution.Reps)) := do
  let externalData := externalHistory.bytes.data
  let prefixData := prefixHistory.data
  let (output, litPos, reps) := st
  if litPos + seq.literalLength > literals.size then
    throw .literalsOverrun
  if output.size + seq.literalLength > blockMax then
    throw .decompressedBlockTooLarge
  let output := output ++
    (literals.extract litPos (litPos + seq.literalLength)).data
  let litPos := litPos + seq.literalLength
  let (offset, reps) ←
    Execution.resolveOffset reps seq.literalLength seq.offsetValue
  if offset == 0 then
    throw .offsetZero
  Execution.checkOffset cfg externalHistory offset windowSize
    (prefixHistory.size + output.size) prefixHistory.size
  if output.size + seq.matchLength > blockMax then
    throw .decompressedBlockTooLarge
  let mut output := output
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
  return .yield (output, litPos, reps)

/-- `Execution.executeSequences` is the loop over `execStep`,
followed by the trailing-literals loop. -/
theorem executeSequences_eq (cfg : DecoderConfig)
    (windowSize blockMax : Nat)
    (externalHistory : ExternalHistory) (prefixHistory literals : ByteArray)
    (seqs : Array Sequences.Sequence) (reps : Execution.Reps) :
    Execution.executeSequences cfg windowSize blockMax externalHistory
        prefixHistory literals seqs reps =
      (forIn seqs (#[], 0, reps)
        (fun seq st => execStep cfg windowSize blockMax externalHistory
          prefixHistory literals seq st)).bind
        (fun st =>
          if st.1.size + (literals.size - st.2.1) > blockMax then
            .error .decompressedBlockTooLarge
          else
            return (st.1 ++ (literals.extract st.2.1 literals.size).data,
              st.2.2)) := by
  simp only [Execution.executeSequences, execStep]
  rfl

/-- Introduction for `Except.bind` succeeding. -/
theorem bind_ok_intro {α β : Type} {m : DecodeResult α}
    {f : α → DecodeResult β} {a : α} {b : β}
    (hm : m = .ok a) (hf : f a = .ok b) : (m >>= f) = .ok b := by
  rw [hm]
  exact hf

/-- One-step monotonicity: a step that succeeds under a stricter
config succeeds identically under a looser one. -/
theorem execStep_mono {cfg1 cfg2 : DecoderConfig}
    (h : Zstd.DecoderConfigLe cfg1 cfg2) (windowSize blockMax : Nat)
    (externalHistory : ExternalHistory) (prefixHistory literals : ByteArray)
    (seq : Sequences.Sequence)
    (st : Array UInt8 × Nat × Execution.Reps)
    (out : ForInStep (Array UInt8 × Nat × Execution.Reps)) :
    execStep cfg1 windowSize blockMax externalHistory prefixHistory
        literals seq st = .ok out →
    execStep cfg2 windowSize blockMax externalHistory prefixHistory
        literals seq st = .ok out := by
  intro h1
  obtain ⟨output, litPos, reps⟩ := st
  simp only [execStep] at h1 ⊢
  by_cases hlit : litPos + seq.literalLength > literals.size
  · simp only [hlit, ite_true, Bind.bind, Except.bind] at h1
    cases h1
  · rw [ite_eq_right (by simpa using hlit : ¬ (litPos +
        seq.literalLength > literals.size))] at h1 ⊢
    by_cases hlit2 : output.size + seq.literalLength > blockMax
    · simp only [hlit2, ite_true, Bind.bind, Except.bind] at h1
      cases h1
    · rw [ite_eq_right (by simpa using hlit2 : ¬ (output.size +
          seq.literalLength > blockMax))] at h1 ⊢
      obtain ⟨p, hr, hrest⟩ := bind_ok_inv h1
      obtain ⟨offset, reps'⟩ := p
      simp only [hr, Bind.bind, Except.bind] at ⊢
      by_cases hoff : offset = 0
      · subst hoff
        have hthrow : (throw DecodeError.offsetZero :
            DecodeResult (ForInStep (Array UInt8 × Nat ×
              Execution.Reps))) = .error DecodeError.offsetZero := rfl
        simp only [hthrow, Bind.bind, Except.bind_error] at hrest
        cases hrest
      · dsimp only at hrest ⊢
        simp only [show (offset == 0) = false by simp [hoff],
          Bool.false_eq_true, ite_false] at hrest ⊢
        obtain ⟨u, hc1, hrest⟩ := bind_ok_inv hrest
        have hc2 := checkOffset_mono h _ _ _ _ _ hc1
        cases u
        refine bind_ok_intro hc2 ?_
        exact hrest

/-- Inversion for `Except.map` succeeding. -/
theorem executeSequences_mono {cfg1 cfg2 : DecoderConfig}
    (h : Zstd.DecoderConfigLe cfg1 cfg2)
    (windowSize blockMax : Nat)
    (externalHistory : ExternalHistory) (prefixHistory literals : ByteArray)
    (seqs : Array Sequences.Sequence) (reps : Execution.Reps)
    (r : Array UInt8 × Execution.Reps) :
    Execution.executeSequences cfg1 windowSize blockMax
        externalHistory prefixHistory literals seqs reps = .ok r →
    Execution.executeSequences cfg2 windowSize blockMax
        externalHistory prefixHistory literals seqs reps = .ok r := by
  intro h1
  rw [executeSequences_eq] at h1 ⊢
  obtain ⟨st, hst, hpost⟩ := bind_ok_inv h1
  have hst' : List.forIn'.loop seqs.toList
      (fun a _ b => (fun seq st => execStep cfg1 windowSize blockMax
        externalHistory prefixHistory literals seq st) a b)
      seqs.toList (#[], 0, reps)
      ⟨[], rfl⟩ = .ok st := by
    have h := hst
    rw [← Array.forIn_toList] at h
    exact h
  obtain ⟨st2, hf2, hrel⟩ := forIn'_loop_rel
    (fun seq st => execStep cfg1 windowSize blockMax
      externalHistory prefixHistory literals seq st)
    (fun seq st => execStep cfg2 windowSize blockMax
      externalHistory prefixHistory literals seq st)
    (fun a b => a = b)
    (by
      intro seq s1 s2 hs out1 hout1
      subst hs
      have he2 := execStep_mono h windowSize blockMax
        externalHistory prefixHistory literals seq s1 out1 hout1
      refine ⟨out1, he2, ?_⟩
      cases out1 <;> exact rfl)
    seqs.toList seqs.toList ⟨[], rfl⟩
    (#[], 0, reps)
    (#[], 0, reps)
    rfl st hst'
  subst hrel
  have hf2' : forIn seqs (#[], 0, reps)
      (fun seq st => execStep cfg2 windowSize blockMax
        externalHistory prefixHistory literals seq st) = .ok st := by
    rw [← Array.forIn_toList]
    exact hf2
  rw [hf2']
  exact hpost

/-- Two block contexts are related when they agree on everything
but the configuration. -/
def CtxRel (cfg2 : DecoderConfig) (x y : Block.Ctx) : Prop :=
  y = { x with cfg := cfg2 }

/-- Block monotonicity: literals and sequences decoding do not
consult the configuration, and execution is monotone, so a block
that decompresses under `x` decompresses identically under a looser
`y`, ending in related contexts. -/
theorem block_mono {cfg2 : DecoderConfig} {x y : Block.Ctx}
    (hrel : CtxRel cfg2 x y) (h : Zstd.DecoderConfigLe x.cfg cfg2)
    (output content : ByteArray) (blockOut : Array UInt8)
    (x' : Block.Ctx) :
    Block.decodeCompressedBlock x output content =
      .ok (blockOut, x') →
    ∃ y', Block.decodeCompressedBlock y output content =
      .ok (blockOut, y') ∧ CtxRel cfg2 x' y' := by
  intro h1
  subst hrel
  simp only [Block.decodeCompressedBlock] at h1 ⊢
  cases hl : Literals.decodeLiterals x.huffmanTable content with
  | error e =>
    simp only [hl] at h1
    cases h1
  | ok p =>
    obtain ⟨literals, huffmanTable', litConsumed⟩ := p
    simp only [hl] at h1 ⊢
    cases hs : Sequences.decodeSequencesSection x.seqTables
        (content.extract litConsumed content.size) with
    | error e =>
      simp only [hs, Bind.bind, Except.bind] at h1
      cases h1
    | ok q =>
      obtain ⟨seqs, tables'⟩ := q
      simp only [hs, Bind.bind, Except.bind] at h1 ⊢
      cases he : Execution.executeSequences x.cfg x.windowSize
          (min x.windowSize Block.maxBlockSize)
          x.externalHistory output ⟨literals⟩ seqs x.reps with
      | error e =>
        simp only [he] at h1
        cases h1
      | ok s =>
        obtain ⟨blockOut', reps'⟩ := s
        simp only [he, Except.pure_ok] at h1 ⊢
        have he2 : Execution.executeSequences cfg2 x.windowSize
            (min x.windowSize Block.maxBlockSize)
            x.externalHistory output ⟨literals⟩ seqs x.reps =
            .ok (blockOut', reps') :=
          executeSequences_mono h x.windowSize
            (min x.windowSize Block.maxBlockSize) x.externalHistory output
            ⟨literals⟩ seqs x.reps (blockOut', reps') he
        simp only [he2] at ⊢
        injection h1 with h1
        obtain ⟨rfl, rfl⟩ := h1
        exact ⟨_, rfl, rfl⟩

/-- Decompression preserves the context's configuration. -/
theorem block_cfg {ctx : Block.Ctx} {output content : ByteArray}
    {blockOut : Array UInt8} {ctx' : Block.Ctx} :
    Block.decodeCompressedBlock ctx output content =
      .ok (blockOut, ctx') → ctx'.cfg = ctx.cfg := by
  intro h1
  simp only [Block.decodeCompressedBlock] at h1
  cases hl : Literals.decodeLiterals ctx.huffmanTable content with
  | error e =>
    simp only [hl] at h1
    cases h1
  | ok p =>
    obtain ⟨literals, huffmanTable', litConsumed⟩ := p
    simp only [hl] at h1
    cases hs : Sequences.decodeSequencesSection ctx.seqTables
        (content.extract litConsumed content.size) with
    | error e =>
      simp only [hs, Bind.bind, Except.bind] at h1
      cases h1
    | ok q =>
      obtain ⟨seqs, tables'⟩ := q
      simp only [hs, Bind.bind, Except.bind] at h1
      cases he : Execution.executeSequences ctx.cfg ctx.windowSize
          (min ctx.windowSize Block.maxBlockSize)
          ctx.externalHistory output ⟨literals⟩ seqs ctx.reps with
      | error e =>
        simp only [he] at h1
        cases h1
      | ok s =>
        obtain ⟨blockOut', reps'⟩ := s
        simp only [he, Except.pure_ok] at h1
        injection h1 with h1
        obtain ⟨rfl, rfl⟩ := h1
        rfl

/-- One-block monotonicity: header parsing, raw and RLE blocks do
not consult the configuration, and compressed blocks go through
`block_mono`. -/
theorem decodeBlock_mono {cfg2 : DecoderConfig} {x y : Block.Ctx}
    (hrel : CtxRel cfg2 x y) (h : Zstd.DecoderConfigLe x.cfg cfg2)
    (blockMax : Nat) (output : ByteArray) (cursor : Bits.Cursor)
    (isLast : Bool) (out : Array UInt8) (cursor' : Bits.Cursor)
    (x' : Block.Ctx) :
    Block.decodeBlock blockMax x output cursor =
      .ok (isLast, out, cursor', x') →
    ∃ y', Block.decodeBlock blockMax y output cursor =
      .ok (isLast, out, cursor', y') ∧ CtxRel cfg2 x' y' := by
  intro h1
  subst hrel
  simp only [Block.decodeBlock, Block.parseBlock, Block.executeBlock] at h1 ⊢
  cases hr : cursor.readUIntLE 3 with
  | error e =>
    simp only [hr, Bind.bind, Except.bind] at h1
    cases h1
  | ok p =>
    obtain ⟨blockHeader, cursor'⟩ := p
    simp only [hr, Bind.bind, Except.bind] at h1 ⊢
    by_cases ht0 : (Bits.bitField blockHeader 1 2) = 0
    · by_cases hbig : Bits.bitField blockHeader 3 21 > blockMax
      · have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) = .raw := by rw [ht0]; decide
        simp only [htype] at h1
        simp [hbig] at h1
      · cases hr2 : cursor'.readBytes (Bits.bitField blockHeader 3 21) with
        | error e =>
          simp only [ht0, hbig, hr2, Bind.bind, Except.bind] at h1
          cases h1
        | ok q =>
          obtain ⟨content, cursor''⟩ := q
          simp only [ht0, hbig, hr2, Except.pure_ok] at h1 ⊢
          injection h1 with h1
          obtain ⟨rfl, rfl, rfl, rfl⟩ := h1
          exact ⟨{ x with cfg := cfg2 }, rfl, rfl⟩
    · by_cases ht1 : (Bits.bitField blockHeader 1 2) = 1
      · by_cases hbig : (decide (Bits.bitField blockHeader 3 21 > blockMax) ||
            blockMax == 0) = true
        · have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) = .rle := by rw [ht1]; decide
          simp only [htype] at h1
          simp [hbig] at h1
        · cases hr2 : cursor'.readByte with
          | error e =>
            simp only [ht1, hbig, hr2, Bind.bind, Except.bind] at h1
            cases h1
          | ok q =>
            obtain ⟨byte, cursor''⟩ := q
            simp only [ht1, hbig, hr2, Except.pure_ok] at h1 ⊢
            injection h1 with h1
            obtain ⟨rfl, rfl, rfl, rfl⟩ := h1
            exact ⟨{ x with cfg := cfg2 }, rfl, rfl⟩
      · by_cases ht2 : (Bits.bitField blockHeader 1 2) = 2
        · by_cases hbig : Bits.bitField blockHeader 3 21 > blockMax
          · have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) = .compressed := by rw [ht2]; decide
            simp only [htype] at h1
            simp [hbig] at h1
          · cases hr2 : cursor'.readBytes (Bits.bitField blockHeader 3 21) with
            | error e =>
              simp only [ht2, hbig, hr2, Bind.bind, Except.bind] at h1
              cases h1
            | ok q =>
              obtain ⟨content, cursor''⟩ := q
              have hof : Block.BlockType.ofNat 2 =
                  Block.BlockType.compressed := rfl
              cases hb : Block.decodeCompressedBlock x output
                  content with
              | error e =>
                simp [ht2, hbig, hr2, hb, hof, Except.pure_ok] at h1
              | ok s =>
                obtain ⟨blockOut, x''⟩ := s
                obtain ⟨y'', hb2, hrel2⟩ := block_mono
                  (x := x) (y := { x with cfg := cfg2 }) rfl h
                  output content blockOut x'' hb
                by_cases hbig2 : blockOut.size > blockMax
                · have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) = .compressed := by rw [ht2]; decide
                  simp [htype, hbig, hr2, hb, hbig2, hof,
                    Except.pure_ok] at h1
                · have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) = .compressed := by rw [ht2]; decide
                  simp [htype, hbig, hr2, hb, hbig2, hof,
                    Except.pure_ok] at h1
                  obtain ⟨rfl, rfl, rfl, rfl⟩ := h1
                  refine ⟨y'', ?_, hrel2⟩
                  simp [htype, hb2, hbig, hbig2, Except.pure_ok]
        · have hle : Bits.bitField blockHeader 1 2 ≤ 3 := by
            unfold Bits.bitField
            exact Nat.and_le_right
          have hb : Bits.bitField blockHeader 1 2 < 4 := Nat.lt_succ_of_le hle
          have key : ∀ v : Nat, v < 4 → v ≠ 0 → v ≠ 1 → v ≠ 2 → v = 3 := by
            intro v h4 h0 h1 h2
            omega
          have hv : Bits.bitField blockHeader 1 2 = 3 := key _ hb ht0 ht1 ht2
          have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) = .reserved := by rw [hv]; decide
          simp [htype] at h1

/-- Decoding a block preserves the context's configuration
(raw and RLE blocks keep the context; compressed blocks go
through `block_cfg`). -/
theorem decodeBlock_cfg {blockMax : Nat} {ctx : Block.Ctx}
    {output : ByteArray} {cursor : Bits.Cursor} {isLast : Bool}
    {out : Array UInt8} {cursor' : Bits.Cursor} {ctx' : Block.Ctx} :
    Block.decodeBlock blockMax ctx output cursor =
      .ok (isLast, out, cursor', ctx') → ctx'.cfg = ctx.cfg := by
  intro h1
  simp only [Block.decodeBlock, Block.parseBlock, Block.executeBlock] at h1
  cases hr : cursor.readUIntLE 3 with
  | error e =>
    simp only [hr, Bind.bind, Except.bind] at h1
    cases h1
  | ok p =>
    obtain ⟨blockHeader, cursor'⟩ := p
    simp only [hr, Bind.bind, Except.bind] at h1
    by_cases ht0 : (Bits.bitField blockHeader 1 2) = 0
    · by_cases hbig : Bits.bitField blockHeader 3 21 > blockMax
      · have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) = .raw := by rw [ht0]; decide
        simp only [htype] at h1
        simp [hbig] at h1
      · cases hr2 : cursor'.readBytes (Bits.bitField blockHeader 3 21) with
        | error e =>
          simp only [ht0, hbig, hr2, Bind.bind, Except.bind] at h1
          cases h1
        | ok q =>
          obtain ⟨content, cursor''⟩ := q
          simp only [ht0, hbig, hr2, Except.pure_ok] at h1
          injection h1 with h1
          obtain ⟨rfl, rfl, rfl, rfl⟩ := h1
          rfl
    · by_cases ht1 : (Bits.bitField blockHeader 1 2) = 1
      · by_cases hbig : (decide (Bits.bitField blockHeader 3 21 > blockMax) ||
            blockMax == 0) = true
        · have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) = .rle := by rw [ht1]; decide
          simp only [htype] at h1
          simp [hbig] at h1
        · cases hr2 : cursor'.readByte with
          | error e =>
            simp only [ht1, hbig, hr2, Bind.bind, Except.bind] at h1
            cases h1
          | ok q =>
            obtain ⟨byte, cursor''⟩ := q
            simp only [ht1, hbig, hr2, Except.pure_ok] at h1
            injection h1 with h1
            obtain ⟨rfl, rfl, rfl, rfl⟩ := h1
            rfl
      · by_cases ht2 : (Bits.bitField blockHeader 1 2) = 2
        · by_cases hbig : Bits.bitField blockHeader 3 21 > blockMax
          · have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) = .compressed := by rw [ht2]; decide
            simp only [htype] at h1
            simp [hbig] at h1
          · cases hr2 : cursor'.readBytes (Bits.bitField blockHeader 3 21) with
            | error e =>
              simp only [ht2, hbig, hr2, Bind.bind, Except.bind] at h1
              cases h1
            | ok q =>
              obtain ⟨content, cursor''⟩ := q
              have hof : Block.BlockType.ofNat 2 =
                  Block.BlockType.compressed := rfl
              cases hb : Block.decodeCompressedBlock ctx output
                  content with
              | error e =>
                simp [ht2, hbig, hr2, hb, hof, Except.pure_ok] at h1
              | ok s =>
                obtain ⟨blockOut, ctx''⟩ := s
                by_cases hbig2 : blockOut.size > blockMax
                · have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) = .compressed := by rw [ht2]; decide
                  simp [htype, hbig, hr2, hb, hbig2, hof,
                    Except.pure_ok] at h1
                · have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) = .compressed := by rw [ht2]; decide
                  simp [htype, hbig, hr2, hb, hbig2, hof,
                    Except.pure_ok] at h1
                  obtain ⟨rfl, rfl, rfl, rfl⟩ := h1
                  exact block_cfg hb
        · have hle : Bits.bitField blockHeader 1 2 ≤ 3 := by
            unfold Bits.bitField
            exact Nat.and_le_right
          have hb : Bits.bitField blockHeader 1 2 < 4 := Nat.lt_succ_of_le hle
          have key : ∀ v : Nat, v < 4 → v ≠ 0 → v ≠ 1 → v ≠ 2 → v = 3 := by
            intro v h4 h0 h1 h2
            omega
          have hv : Bits.bitField blockHeader 1 2 = 3 := key _ hb ht0 ht1 ht2
          have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) = .reserved := by rw [hv]; decide
          simp [htype] at h1

/-- Pointwise-equal step functions give equal `forIn` loops. -/
abbrev BlockState := Option (Array UInt8 × Bits.Cursor × Block.Ctx) ×
  Block.Ctx × Array UInt8 × Bits.Cursor

/-- Two block-loop states are related when their outputs and
cursors agree, their contexts are related, the first context still
carries the stricter configuration, and their early-return slots
agree up to the same context relation. -/
def BlockRel (cfg1 cfg2 : DecoderConfig) (s1 s2 : BlockState) :
    Prop :=
  ((s1.1 = none ∧ s2.1 = none) ∨
    ∃ out cursor' y1 y2, s1.1 = some (out, cursor', y1) ∧
      s2.1 = some (out, cursor', y2) ∧ CtxRel cfg2 y1 y2) ∧
  s1.2.2.1 = s2.2.2.1 ∧ s1.2.2.2 = s2.2.2.2 ∧
  CtxRel cfg2 s1.2.1 s2.2.1 ∧ s1.2.1.cfg = cfg1

/-- One iteration of the block loop: decode one block with
`Block.decodeBlock`, finishing on its `Last_Block` bit.
`decodeBlocks_forIn` below ties it to `Frame.decodeBlocks`. -/
def blockStep (blockMax : Nat) (st : BlockState) :
    DecodeResult (ForInStep BlockState) := do
  let (isLast, blockOutput, cursor, ctx) ←
    Block.decodeBlock blockMax st.2.1 ⟨st.2.2.1⟩ st.2.2.2
  let produced := st.2.2.1 ++ blockOutput
  if isLast then
    return .done (some (produced, cursor, ctx), ctx, produced, cursor)
  return .yield (none, ctx, produced, cursor)

/-- `Frame.decodeBlocks` is the block loop over `blockStep`. -/
theorem decodeBlocks_forIn (blockMax : Nat) (ctx : Block.Ctx)
    (output : Array UInt8) (cursor : Bits.Cursor) :
    Frame.decodeBlocks blockMax ctx output cursor =
    (do
      let __s ← forIn [:cursor.bytes.size + 1]
        (none, ctx, output, cursor) (fun _ st => blockStep blockMax st)
      match __s.1 with
      | some r => pure r
      | none => throw .impossible) := by
  simp only [Frame.decodeBlocks, blockStep]
  congr 1
  · funext __s
    cases h : __s.1 <;> rfl

/-- Block-loop monotonicity. Raw and RLE blocks never touch the
context; compressed blocks go through `block_mono`. -/
theorem decodeBlocks_mono {cfg1 cfg2 : DecoderConfig}
    (h : Zstd.DecoderConfigLe cfg1 cfg2) (blockMax : Nat) (x : Block.Ctx)
    (output : Array UInt8) (cursor : Bits.Cursor)
    (out : Array UInt8) (cursor' : Bits.Cursor) (x' : Block.Ctx) :
    x.cfg = cfg1 →
    Frame.decodeBlocks blockMax x output cursor = .ok (out, cursor', x') →
    ∃ y', Frame.decodeBlocks blockMax { x with cfg := cfg2 } output
      cursor = .ok (out, cursor', y') ∧ CtxRel cfg2 x' y' := by
  intro hcfg h1
  rw [decodeBlocks_forIn] at h1
  obtain ⟨st, hst, hpost⟩ := bind_ok_inv h1
  have hslot : st.1 = some (out, cursor', x') := by
    cases hslot : st.1 with
    | none =>
      simp [hslot] at hpost
    | some r =>
      simp only [hslot] at hpost
      injection hpost with hpost
      rw [hpost]
  have hst' : List.forIn'.loop (List.range' 0 (cursor.bytes.size + 1) 1)
      (fun a _ b => (fun _ st => blockStep blockMax st) a b)
      (List.range' 0 (cursor.bytes.size + 1) 1) (none, x, output, cursor)
      ⟨[], rfl⟩ = Except.ok st := by
    have h := hst
    rw [Std.Legacy.Range.forIn_eq_forIn_range'] at h
    dsimp only [Std.Legacy.Range.size] at h
    rw [show (cursor.bytes.size + 1 - 0 + 1 - 1) / 1 =
      cursor.bytes.size + 1 by omega] at h
    exact h
  obtain ⟨st2, hf2, hrel⟩ := forIn'_loop_rel
    (fun _ st => blockStep blockMax st)
    (fun _ st => blockStep blockMax st)
    (BlockRel cfg1 cfg2)
    (by
      intro _ s1 s2 hs out1 hout1
      obtain ⟨hslot, hbuf, hcur, hctx, hcfg1⟩ := hs
      obtain ⟨slot1, ctx1, buf1, cursor1⟩ := s1
      obtain ⟨slot2, ctx2, buf2, cursor2⟩ := s2
      dsimp only at hslot hbuf hcur hctx hcfg1
      subst hbuf
      subst hcur
      have hctx' : ctx2 = { ctx1 with cfg := cfg2 } := hctx
      subst hctx'
      cases hb : Block.decodeBlock blockMax ctx1 ⟨buf1⟩ cursor1 with
      | error e =>
        simp only [blockStep, hb, Bind.bind, Except.bind] at hout1
        cases hout1
      | ok result =>
        obtain ⟨isLast, output', cursor', ctx1'⟩ := result
        obtain ⟨ctx2', hb2, hrel2⟩ := decodeBlock_mono
          (x := ctx1) (y := { ctx1 with cfg := cfg2 }) rfl
          (by rw [hcfg1]; exact h) blockMax ⟨buf1⟩ cursor1 isLast
          output' cursor' ctx1' hb
        have hcfg1' : ctx1'.cfg = cfg1 :=
          (decodeBlock_cfg hb).trans hcfg1
        -- Appending the block output is the same for both
        -- configurations; take its result from the first step.
        simp only [blockStep, hb, Bind.bind, Except.bind] at hout1
        by_cases hlast : isLast = true
        · rw [if_pos hlast] at hout1
          injection hout1 with hout1
          subst hout1
          refine ⟨.done (some (buf1 ++ output', cursor', ctx2'),
            ctx2', buf1 ++ output', cursor'), ?_, ?_⟩
          · refine bind_ok_intro hb2 ?_
            dsimp only
            rw [if_pos hlast]
            rfl
          · show BlockRel cfg1 cfg2 _ _
            exact ⟨Or.inr ⟨buf1 ++ output', cursor', ctx1', ctx2',
              rfl, rfl, hrel2⟩, rfl, rfl, hrel2, hcfg1'⟩
        · rw [if_neg hlast] at hout1
          injection hout1 with hout1
          subst hout1
          refine ⟨.yield (none, ctx2', buf1 ++ output', cursor'), ?_, ?_⟩
          · refine bind_ok_intro hb2 ?_
            dsimp only
            rw [if_neg hlast]
            rfl
          · show BlockRel cfg1 cfg2 _ _
            exact ⟨Or.inl ⟨rfl, rfl⟩, rfl, rfl, hrel2, hcfg1'⟩)
    (List.range' 0 (cursor.bytes.size + 1) 1)
    (List.range' 0 (cursor.bytes.size + 1) 1) ⟨[], rfl⟩
    (none, x, output, cursor)
    (none, { x with cfg := cfg2 }, output, cursor)
    ⟨Or.inl ⟨rfl, rfl⟩, rfl, rfl, rfl, hcfg⟩ st hst'
  obtain ⟨hslot2, hbuf2, hcur2, hctx2, -⟩ := hrel
  obtain ⟨y'', hslot2', hy'⟩ : ∃ y'', st2.1 = some (out, cursor', y'') ∧
      CtxRel cfg2 x' y'' := by
    cases hslot2 with
    | inl hn =>
      rw [hslot] at hn
      cases hn.1
    | inr hex =>
      obtain ⟨o, c, y1, y2, h1e, h2e, hrelc⟩ := hex
      rw [hslot] at h1e
      injection h1e with h1e
      obtain ⟨rfl, rfl, rfl⟩ := h1e
      exact ⟨y2, h2e, hrelc⟩
  refine ⟨y'', ?_, hy'⟩
  rw [decodeBlocks_forIn]
  have hfor : forIn [:cursor.bytes.size + 1]
      (none, { x with cfg := cfg2 }, output, cursor)
      (fun _ st => blockStep blockMax st) = Except.ok st2 := by
    have hforList : forIn (List.range' 0 (cursor.bytes.size + 1) 1)
        (none, { x with cfg := cfg2 }, output, cursor)
        (fun _ st => blockStep blockMax st) = .ok st2 := hf2
    rw [Std.Legacy.Range.forIn_eq_forIn_range']
    dsimp only [Std.Legacy.Range.size]
    rw [show (cursor.bytes.size + 1 - 0 + 1 - 1) / 1 =
      cursor.bytes.size + 1 by omega]
    exact hforList
  rw [hfor]
  simp only [Bind.bind, Except.bind, hslot2', Except.pure_ok]

/-- Header parsing is monotone in the optional window limit:
the limit is consulted only in the final window check, so a
parse that passes a stricter limit passes a looser one with
the same result. -/
theorem parseHeader_mono {cap1 cap2 : Option Nat}
    (hcap : WindowSizeLe cap1 cap2)
    (cursor : Bits.Cursor) (header : Frame.Header)
    (cursor' : Bits.Cursor) :
    Frame.parseHeader cap1 cursor = .ok (header, cursor') →
    Frame.parseHeader cap2 cursor = .ok (header, cursor') := by
  intro h1
  simp only [Frame.parseHeader] at h1 ⊢
  obtain ⟨p, hf, hfin⟩ := bind_ok_inv h1
  obtain ⟨header0, cursor0⟩ := p
  cases hlog : header0.windowLog with
  | none =>
    cases cap1 with
    | none =>
      cases cap2 with
      | none =>
        refine bind_ok_intro hf ?_
        simpa [hlog] using hfin
      | some limit2 =>
        simp [WindowSizeLe] at hcap
    | some limit1 =>
      cases cap2 with
      | none =>
        by_cases hw : header0.windowSize > limit1
        · simp [hlog, hw] at hfin
          cases hfin
        · simp [hlog, hw] at hfin
          refine bind_ok_intro hf ?_
          simpa [hlog] using hfin
      | some limit2 =>
        have hle : limit1 ≤ limit2 := hcap
        by_cases hw : header0.windowSize > limit1
        · simp [hlog, hw] at hfin
          cases hfin
        · have hw2 : ¬ header0.windowSize > limit2 := by omega
          simp [hlog, hw] at hfin
          refine bind_ok_intro hf ?_
          simpa [hlog, hw2] using hfin
  | some log =>
    by_cases hbig : log > maxWindowLog
    · simp [hlog, hbig] at hfin
      cases hfin
    · cases cap1 with
      | none =>
        cases cap2 with
        | none =>
          refine bind_ok_intro hf ?_
          simpa [hlog, hbig] using hfin
        | some limit2 =>
          simp [WindowSizeLe] at hcap
      | some limit1 =>
        cases cap2 with
        | none =>
          by_cases hw : header0.windowSize > limit1
          · simp [hlog, hbig, hw] at hfin
            cases hfin
          · simp [hlog, hbig, hw] at hfin
            refine bind_ok_intro hf ?_
            simpa [hlog, hbig] using hfin
        | some limit2 =>
          have hle : limit1 ≤ limit2 := hcap
          by_cases hw : header0.windowSize > limit1
          · simp [hlog, hbig, hw] at hfin
            cases hfin
          · have hw2 : ¬ header0.windowSize > limit2 := by omega
            simp [hlog, hbig, hw] at hfin
            refine bind_ok_intro hf ?_
            simpa [hlog, hbig, hw2] using hfin

/-- Frame monotonicity after the magic: header parsing and
trailing checks do not consult the configuration beyond the
optional window limit; the block loop is monotone. -/
theorem decodeFrameAfterMagic_mono {cfg1 cfg2 : DecoderConfig}
    (h : Zstd.DecoderConfigLe cfg1 cfg2) (dict : Dictionary.Dictionary) (cursor : Bits.Cursor)
    (out : Array UInt8) (cursor' : Bits.Cursor) :
    Frame.decodeFrameAfterMagic cfg1 dict cursor = .ok (out, cursor') →
    Frame.decodeFrameAfterMagic cfg2 dict cursor = .ok (out, cursor') := by
  intro h1
  simp only [Frame.decodeFrameAfterMagic] at h1 ⊢
  cases hp : Frame.parseHeader cfg1.maxWindowSize cursor with
  | error e =>
    simp only [hp, Bind.bind, Except.bind] at h1
    cases h1
  | ok q =>
    obtain ⟨header, cursor1⟩ := q
    have hp2 := parseHeader_mono h.2.2 cursor header cursor1 hp
    simp only [hp, Bind.bind, Except.bind] at h1
    simp only [hp2, Bind.bind, Except.bind] at ⊢
    by_cases hdict : (header.dictId != 0 &&
        dict.id != header.dictId) = true
    · simp [hdict] at h1
    · rw [ite_eq_right hdict] at h1 ⊢
      cases hb : Frame.decodeBlocks (min header.windowSize Block.maxBlockSize)
          (Block.initialCtx cfg1 header.windowSize dict) #[] cursor1 with
      | error e =>
        simp only [hb, Bind.bind, Except.bind] at h1
        cases h1
      | ok s =>
        obtain ⟨output, cursor2, ctx'⟩ := s
        simp only [hb, Bind.bind, Except.bind] at h1 ⊢
        obtain ⟨y', hb2, -⟩ := decodeBlocks_mono h
          (min header.windowSize Block.maxBlockSize)
          (Block.initialCtx cfg1 header.windowSize dict) #[] cursor1
          output cursor2 ctx' rfl hb
        have hctx : ({ Block.initialCtx cfg1 header.windowSize
            dict with cfg := cfg2 } : Block.Ctx) =
            Block.initialCtx cfg2 header.windowSize dict := rfl
        rw [hctx] at hb2
        simp only [hb2, Bind.bind, Except.bind] at h1 ⊢
        exact h1

/-- Frame monotonicity: the magic check does not consult the
configuration; the rest is `decodeFrameAfterMagic_mono`. -/
theorem decodeNextFrame_mono {cfg1 cfg2 : DecoderConfig}
    (h : Zstd.DecoderConfigLe cfg1 cfg2) (dict : Dictionary.Dictionary)
    (cursor : Bits.Cursor)
    (out : Array UInt8) (cursor' : Bits.Cursor) :
    decodeNextFrame cfg1 dict cursor = .ok (out, cursor') →
    decodeNextFrame cfg2 dict cursor = .ok (out, cursor') := by
  intro h1
  simp only [decodeNextFrame] at h1 ⊢
  cases hr : cursor.readUIntLE 4 with
  | error e =>
    simp only [hr, Bind.bind, Except.bind] at h1
    cases h1
  | ok p =>
    obtain ⟨magic, afterMagic⟩ := p
    simp only [hr, Bind.bind, Except.bind] at h1 ⊢
    by_cases hskip : (Frame.skippableMagicLow <= magic &&
        magic <= Frame.skippableMagicHigh) = true
    · rw [if_pos hskip] at h1 ⊢
      cases hs1 : afterMagic.readUIntLE 4 with
      | error e =>
        simp only [hs1, Bind.bind, Except.bind] at h1
        cases h1
      | ok q =>
        obtain ⟨size, cursor'⟩ := q
        simp only [hs1, Bind.bind, Except.bind] at h1 ⊢
        cases hsk : cursor'.skip size with
        | error e =>
          simp only [hsk, Bind.bind, Except.bind] at h1
          cases h1
        | ok cursor'' =>
          simp only [hsk, Except.pure_ok] at h1 ⊢
          exact h1
    · rw [ite_eq_right hskip] at h1 ⊢
      by_cases hmagic : (magic != Frame.zstdMagic) = true
      · simp [hmagic] at h1
      · rw [ite_eq_right hmagic] at h1 ⊢
        cases hf : Frame.decodeFrameAfterMagic cfg1 dict afterMagic with
        | error e =>
          simp only [hf, Bind.bind, Except.bind] at h1
          cases h1
        | ok s =>
          obtain ⟨frameOutput, cursor'⟩ := s
          have hf2 := decodeFrameAfterMagic_mono h dict afterMagic
            frameOutput cursor' hf
          simp only [hf, hf2, Except.pure_ok] at h1 ⊢
          exact h1

/-- Loop state of `decodeFrames`: the early-return slot, the
output so far, and the cursor. -/
abbrev FrameState := Option (Array UInt8) × Array UInt8 × Bits.Cursor

/-- One iteration of the frame loop, written out for the
monotonicity proof; `decodeFrames_forIn` ties it to
`decodeFrames`. -/
def frameStep (cfg : DecoderConfig) (dict : Dictionary.Dictionary)
    (st : FrameState) : DecodeResult (ForInStep FrameState) := do
  if st.2.2.atEnd then
    return .done (some st.2.1, st.2.1, st.2.2)
  let (frameOutput, cursor) ← decodeNextFrame cfg dict st.2.2
  return .yield (none, st.2.1 ++ frameOutput, cursor)

/-- `decodeFrames` is the frame loop over `frameStep`, after the
empty-input check. -/
theorem decodeFrames_forIn (cfg : DecoderConfig)
    (dict : Dictionary.Dictionary) (input : ByteArray) :
    decodeFrames cfg dict input =
      if input.isEmpty then
        if cfg.strict then .error .emptyInput else .ok #[]
      else
        Except.bind
          (forIn [:input.size + 1]
            (none, #[], { bytes := input, pos := 0 })
            (fun _ st => frameStep cfg dict st))
          (fun st => match st.1 with
            | some r => .ok r
            | none => Except.error DecodeError.impossible) := by
  by_cases hemp : input.isEmpty = true
  · by_cases hs : cfg.strict = true
    · simp only [decodeFrames, hemp, hs]
      rfl
    · simp only [decodeFrames, hemp, hs]
      rfl
  · simp only [decodeFrames, frameStep, hemp]
    congr
    all_goals
      first
        | rfl
        | (funext __s
           cases h : __s.1 <;> rfl)
        | (funext _ st
           by_cases hend : st.2.2.atEnd = true
           · simp [frameStep, hend]
           · cases hn : decodeNextFrame cfg dict st.2.2 with
             | error e => simp [frameStep, hend, hn]
             | ok result =>
               obtain ⟨frameOutput, cursor''⟩ := result
               simp [frameStep, hend, hn])

/-- Multi-frame monotonicity: the empty-input check is the only
place `strict` is consulted, and each frame is monotone. -/
theorem decodeFrames_mono {cfg1 cfg2 : DecoderConfig}
    (h : Zstd.DecoderConfigLe cfg1 cfg2)
    (dict : Dictionary.Dictionary)
    (input : ByteArray) (out : Array UInt8) :
    decodeFrames cfg1 dict input = .ok out →
    decodeFrames cfg2 dict input = .ok out := by
  intro h1
  rw [decodeFrames_forIn] at h1 ⊢
  by_cases hemp : input.isEmpty = true
  · have hs1 : cfg1.strict = false := by
      cases hs : cfg1.strict with
      | false => rfl
      | true =>
        exfalso
        simp [hemp, hs] at h1
    have hs2 : cfg2.strict = false := by
      cases hc : cfg2.strict
      · rfl
      · exact absurd (h.1 hc) (by simp [hs1])
    have hout : out = #[] := by
      have h1' := h1
      simp [hemp, hs1] at h1'
      exact h1'
    subst hout
    simp [hemp, hs2]
  · rw [ite_eq_right hemp] at h1 ⊢
    obtain ⟨st, hst, hpost⟩ := bind_ok_inv h1
    have hslot : st.1 = some out := by
      cases hslot : st.1 with
      | none =>
        simp only [hslot] at hpost
        cases hpost
      | some r =>
        simp only [hslot] at hpost
        injection hpost with hpost
        rw [hpost]
    have hst' : List.forIn'.loop (List.range' 0 (input.size + 1) 1)
        (fun a _ b => (fun _ st => frameStep cfg1 dict st) a b)
        (List.range' 0 (input.size + 1) 1)
        (none, #[], { bytes := input, pos := 0 })
        ⟨[], rfl⟩ = Except.ok st := by
      have h := hst
      rw [Std.Legacy.Range.forIn_eq_forIn_range'] at h
      dsimp only [Std.Legacy.Range.size] at h
      rw [show (input.size + 1 - 0 + 1 - 1) / 1 =
        input.size + 1 by omega] at h
      exact h
    obtain ⟨st2, hf2, hrel⟩ := forIn'_loop_rel
      (fun _ st => frameStep cfg1 dict st)
      (fun _ st => frameStep cfg2 dict st)
      (fun s1 s2 => s1 = s2)
      (by
        intro _ s1 s2 hs out1 hout1
        subst hs
        obtain ⟨slot, output, cursor⟩ := s1
        by_cases hend : cursor.atEnd = true
        · simp only [frameStep, hend, Bind.bind, Except.bind,
            Except.pure_ok] at hout1
          injection hout1 with hout1
          subst hout1
          refine ⟨.done (some output, output, cursor), ?_, rfl⟩
          simp only [frameStep, hend, Bind.bind, Except.bind,
            Except.pure_ok]
          rfl
        · cases hn : decodeNextFrame cfg1 dict cursor with
          | error e =>
            simp only [frameStep, hend, hn, Bind.bind, Except.bind]
              at hout1
            cases hout1
          | ok result =>
            obtain ⟨frameOutput, cursor'⟩ := result
            have hn2 := decodeNextFrame_mono h dict cursor
              frameOutput cursor' hn
            simp only [frameStep, hend, hn, Bind.bind, Except.bind,
              Except.pure_ok] at hout1
            injection hout1 with hout1
            subst hout1
            refine ⟨.yield (none, output ++ frameOutput, cursor'), ?_, rfl⟩
            show frameStep cfg2 dict (slot, output, cursor) =
              .ok (.yield (none, output ++ frameOutput, cursor'))
            simp only [frameStep, hend, hn2, Bind.bind, Except.bind,
              Except.pure_ok, Bool.false_eq_true, ite_false] at ⊢)
      (List.range' 0 (input.size + 1) 1)
      (List.range' 0 (input.size + 1) 1) ⟨[], rfl⟩
      (none, #[], { bytes := input, pos := 0 })
      (none, #[], { bytes := input, pos := 0 }) rfl st hst'
    subst hrel
    have hfor : forIn [:input.size + 1]
        (none, #[], { bytes := input, pos := 0 })
        (fun _ st => frameStep cfg2 dict st) = Except.ok st := by
      have hforList : forIn (List.range' 0 (input.size + 1) 1)
          (none, #[], { bytes := input, pos := 0 })
          (fun _ st => frameStep cfg2 dict st) = .ok st := hf2
      rw [Std.Legacy.Range.forIn_eq_forIn_range']
      dsimp only [Std.Legacy.Range.size]
      rw [show (input.size + 1 - 0 + 1 - 1) / 1 =
        input.size + 1 by omega]
      exact hforList
    rw [hfor]
    simp only [Except.bind_ok, hslot]

/-- If the strictest decoder accepts, every decoder accepts with
the same output. -/
theorem strictest_accepts_all (dict : Dictionary.Dictionary)
    (input : ByteArray) (out : Array UInt8) (cfg : DecoderConfig)
    (hle : Zstd.DecoderConfigLe strictestConfig cfg) :
    decodeFrames strictestConfig dict input = .ok out →
    decodeFrames cfg dict input = .ok out :=
  decodeFrames_mono hle dict input out

/-- If the loosest decoder rejects, every decoder rejects. -/
theorem loosest_rejects_all (dict : Dictionary.Dictionary)
    (input : ByteArray) (cfg : DecoderConfig)
    (hle : Zstd.DecoderConfigLe cfg loosestConfig) :
    (∃ e, decodeFrames loosestConfig dict input = .error e) →
    ∃ e, decodeFrames cfg dict input = .error e := by
  intro h
  obtain ⟨e, he⟩ := h
  cases hc : decodeFrames cfg dict input with
  | error e' => exact ⟨e', rfl⟩
  | ok out =>
    have h2 := decodeFrames_mono hle dict input out hc
    rw [he] at h2
    cases h2

/-- If any decoder rejects, the strictest decoder rejects:
rejection always matches the strictest decoder. -/
theorem rejects_match_strictest (dict : Dictionary.Dictionary)
    (input : ByteArray) (cfg : DecoderConfig)
    (hle : Zstd.DecoderConfigLe strictestConfig cfg) :
    (∃ e, decodeFrames cfg dict input = .error e) →
    ∃ e, decodeFrames strictestConfig dict input = .error e := by
  intro h
  obtain ⟨e, he⟩ := h
  cases hc : decodeFrames strictestConfig dict input with
  | error e' => exact ⟨e', rfl⟩
  | ok out =>
    have h2 := decodeFrames_mono hle dict input out hc
    rw [he] at h2
    cases h2

/-- Join of two optional window limits: no limit if either
side has none, otherwise the larger limit. This is the least
upper bound for `WindowSizeLe`. -/
def joinWindowSize (a b : Option Nat) : Option Nat :=
  match a, b with
  | none, _ => none
  | _, none => none
  | some x, some y => some (max x y)

theorem windowSizeLe_join_left (a b : Option Nat) :
    WindowSizeLe a (joinWindowSize a b) := by
  cases a with
  | none => trivial
  | some x =>
    cases b with
    | none => trivial
    | some y =>
      show x ≤ max x y
      exact Nat.le_max_left x y

theorem windowSizeLe_join_right (a b : Option Nat) :
    WindowSizeLe b (joinWindowSize a b) := by
  cases a with
  | none => trivial
  | some x =>
    cases b with
    | none => trivial
    | some y =>
      show y ≤ max x y
      exact Nat.le_max_right x y

/-- Join of two configurations: non-strict, allows an offset
when either does, and joins the window limits. -/
def joinConfig (cfg1 cfg2 : DecoderConfig) : DecoderConfig where
  strict := false
  offsetAllowed := fun ctx => cfg1.offsetAllowed ctx || cfg2.offsetAllowed ctx
  maxWindowSize := joinWindowSize cfg1.maxWindowSize cfg2.maxWindowSize

theorem le_join_left (cfg1 cfg2 : DecoderConfig) :
    Zstd.DecoderConfigLe cfg1 (joinConfig cfg1 cfg2) := by
  refine ⟨fun h => by simp [joinConfig] at h, fun ctx h => ?_,
    windowSizeLe_join_left cfg1.maxWindowSize cfg2.maxWindowSize⟩
  simp only [joinConfig]
  rw [h]
  rfl

theorem le_join_right (cfg1 cfg2 : DecoderConfig) :
    Zstd.DecoderConfigLe cfg2 (joinConfig cfg1 cfg2) := by
  refine ⟨fun h => by simp [joinConfig] at h, fun ctx h => ?_,
    windowSizeLe_join_right cfg1.maxWindowSize cfg2.maxWindowSize⟩
  simp only [joinConfig]
  rw [h]
  exact Bool.or_true _

/-- Any two configurations above the strictest that both accept
an input produce the same output: both lift to their join, which
is deterministic. -/
theorem accepting_configs_agree (dict : Dictionary.Dictionary)
    (input : ByteArray) {cfg1 cfg2 : DecoderConfig}
    (h1 : Zstd.DecoderConfigLe strictestConfig cfg1)
    (h2 : Zstd.DecoderConfigLe strictestConfig cfg2)
    (out1 out2 : Array UInt8) :
    decodeFrames cfg1 dict input = .ok out1 →
    decodeFrames cfg2 dict input = .ok out2 → out1 = out2 := by
  intro ha1 ha2
  have g1 := decodeFrames_mono (le_join_left cfg1 cfg2) dict input out1 ha1
  have g2 := decodeFrames_mono (le_join_right cfg1 cfg2) dict input out2 ha2
  rw [g2] at g1
  injection g1 with g1
  exact g1.symm

end Zstd.Monotonicity
