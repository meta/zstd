/-
# `DecodeError.impossible` is unreachable

`DecodeError.impossible` marks an internal invariant violation: a
place where the decoder's own earlier checks should have made the
failure impossible, so returning it would mean the specification
itself (not the input) is wrong. It is thrown at proof-obligation
points: checked array lookups whose indices earlier validation
bounds, table-construction slots the construction fills, and the
fallthrough of fuel-bounded loops that bounded fuel makes
unreachable.

This file proves it can never be returned from the top-level
decoders: every function in the decode graph either never throws
it or only propagates it from a subcall, and each throwing point
is discharged by the invariant that guards it — offset validation
in `Execution.executeSequences`, Huffman table completeness for
tables built from weights, and cursor consumption (every block
advances the cursor by at least its 3-byte header, every frame by
at least 8 bytes) for the loop fallthroughs.

The one assumption the proofs make is about dictionaries: a
dictionary's Huffman table, when present, is complete — as every
parsed dictionary's is. `Theorems.lean` states this precisely.

The human-reviewed statements are in `Theorems.lean`; everything
here is proof implementation detail.
-/

import Zstd.Decode
import Zstd.Execution
import Zstd.Block
import Zstd.Frame
import Zstd.Proofs.Monotonicity

namespace Zstd.Proofs

/-! ### Per-bit reference for the bit readers -/

/-- The bit at absolute position `k` of a byte array: bit `k % 8`
of byte `k / 8` (LSB-first per byte), `0` past the end. This is the
per-bit reference for the bit readers. -/
def bitAt (bytes : ByteArray) (k : Nat) : Nat :=
  ((bytes[k / 8]?.getD 0).toNat >>> (k % 8)) &&& 1

/-- The implementation per-bit reader agrees with the reference:
`Bits.bitAt` (reducing modulo `2`) is `bitAt` (masking with `1`). -/
theorem bits_bitAt_eq (data : ByteArray) (i : Nat) :
    Bits.bitAt data i = bitAt data i := by
  cases h : data[i / 8]? with
  | none => simp [Bits.bitAt, bitAt, h]
  | some byte => simp [Bits.bitAt, bitAt, h]

theorem bitAt_le_one (data : ByteArray) (i : Nat) :
    bitAt data i ≤ 1 := by
  unfold bitAt
  exact Nat.and_le_right

theorem bits_bitAt_le_one (data : ByteArray) (i : Nat) :
    Bits.bitAt data i ≤ 1 := by
  rw [bits_bitAt_eq]
  exact bitAt_le_one data i

/-- A `count`-bit field is below `2 ^ count`: each step contributes
one bit below the doubled bound on the rest. -/
theorem bitFieldAt_lt (data : ByteArray) (first count : Nat) :
    Bits.bitFieldAt data first count < 2 ^ count := by
  induction count generalizing first with
  | zero => exact Nat.zero_lt_one
  | succ count ih =>
    have hbit := bits_bitAt_le_one data first
    have hrest := ih (first + 1)
    show Bits.bitAt data first +
        2 * Bits.bitFieldAt data (first + 1) count < 2 ^ (count + 1)
    rw [Nat.pow_succ]
    omega

/-- Throwing a non-`impossible` error is never `impossible`. -/
theorem throw_ne_impossible {e : DecodeError} (h : e ≠ .impossible) :
    (throw e : DecodeResult α) ≠ .error .impossible :=
  fun hh => h (Except.error.inj hh)

/-- A pure value is never `impossible`. -/
theorem pure_ne_impossible (a : α) :
    (pure a : DecodeResult α) ≠ .error .impossible := by
  simp [Except.pure_ok]

/-- An error value other than `impossible` is never `impossible`
(at any result type). -/
theorem error_ne_impossible {e : DecodeError} (h : e ≠ .impossible) :
    (Except.error e : DecodeResult α) ≠ .error .impossible :=
  fun hh => h (Except.error.inj hh)

/-- `throw` in the decoder's result type is `Except.error`, for
rewriting bind heads. -/
theorem throw_eq_error (e : DecodeError) :
    (throw e : DecodeResult α) = Except.error e := rfl

/-- Close a goal whose head is a `throw` of a non-`impossible`
error (possibly under a bind). -/
macro "throw_leaf" : tactic =>
  `(tactic| (simp only [throw_eq_error, Bind.bind, Except.bind_error]; exact error_ne_impossible (by decide)))

/-- Bind propagates `impossible` only from its subcomputations. -/
theorem bind_ne_impossible {m : DecodeResult α}
    {f : α → DecodeResult β} (hm : m ≠ .error .impossible)
    (hf : ∀ a, f a ≠ .error .impossible) :
    (m >>= f) ≠ .error .impossible := by
  cases m with
  | error e =>
    have he : e ≠ .impossible := by
      rintro rfl
      exact hm rfl
    simp only [Bind.bind, Except.bind_error]
    exact error_ne_impossible he
  | ok a =>
    simp only [Bind.bind, Except.bind_ok]
    exact hf a

/-- Bind propagates `impossible` only from its subcomputations;
the continuation only needs checking on actual success values. -/
theorem bind_ne_impossible_of_ok {m : DecodeResult α}
    {f : α → DecodeResult β} (hm : m ≠ .error .impossible)
    (hf : ∀ a, m = .ok a → f a ≠ .error .impossible) :
    (m >>= f) ≠ .error .impossible := by
  cases m with
  | error e =>
    have he : e ≠ .impossible := by
      rintro rfl
      exact hm rfl
    simp only [Bind.bind, Except.bind_error]
    exact error_ne_impossible he
  | ok a =>
    simp only [Bind.bind, Except.bind_ok]
    exact hf a rfl

/-- Success analysis of a bind: if the whole bind succeeds, both
the first computation and the continuation succeeded. -/
theorem bind_ok_cases {m : DecodeResult α} {f : α → DecodeResult β}
    (h : (m >>= f) = .ok b) :
    ∃ a, m = .ok a ∧ f a = .ok b := by
  cases m with
  | error e =>
    simp only [Bind.bind, Except.bind_error] at h
    cases h
  | ok a =>
    simp only [Bind.bind, Except.bind_ok] at h
    exact ⟨a, rfl, h⟩

/-- Loop invariant on success: if every step, started in a state
satisfying `P` for the remaining list, succeeds only with a `yield`
whose state satisfies `P` for the tail, then a successful loop ends
in a state satisfying `P` for the empty list. -/
theorem forIn'_loop_ok_invariant {α β : Type} {P : List α → β → Prop}
    {step : α → β → DecodeResult (ForInStep β)}
    (hstep : ∀ (a : α) (as : List α) (b : β), P (a :: as) b →
      ∀ out, step a b = .ok out → ∃ b', out = .yield b' ∧ P as b') :
    ∀ (as orig : List α) (prf : ∃ bs, bs ++ as = orig) (init final : β),
      P as init →
      List.forIn'.loop orig (fun a _ b => step a b) as init prf =
        .ok final → P [] final := by
  intro as
  induction as with
  | nil =>
    intro orig prf init final hP h
    simp only [List.forIn'.loop, Except.pure_ok] at h
    cases h
    exact hP
  | cons a as ih =>
    intro orig prf init final hP h
    simp only [List.forIn'.loop] at h
    cases hs : step a init with
    | error e =>
      simp only [hs, Bind.bind, Except.bind_error] at h
      cases h
    | ok out =>
      obtain ⟨b', hout, hP'⟩ := hstep a as init hP out hs
      rw [hs, hout] at h
      simp only [Bind.bind, Except.bind] at h
      exact ih orig _ b' final hP' h

/-- `forIn` form of `forIn'_loop_ok_invariant`. -/
theorem forIn_ok_invariant {α β : Type} {xs : List α}
    {P : List α → β → Prop} {init final : β}
    {step : α → β → DecodeResult (ForInStep β)}
    (hstep : ∀ (a : α) (as : List α) (b : β), P (a :: as) b →
      ∀ out, step a b = .ok out → ∃ b', out = .yield b' ∧ P as b')
    (hinit : P xs init)
    (h : forIn xs init step = .ok final) : P [] final :=
  forIn'_loop_ok_invariant hstep xs xs ⟨[], rfl⟩ init final hinit h

/-- Checked set on an in-bounds index never returns `impossible`. -/
theorem setOrImpossible_ne_of_lt {α : Type} {entries : Array α}
    {index : Nat} {entry : α} (h : index < entries.size) :
    entries.setOrImpossible index entry ≠ .error .impossible := by
  unfold Array.setOrImpossible
  rw [dif_pos h]
  exact pure_ne_impossible _

/-- Loop step analysis under an invariant over the remaining
list: if each step, started in a state satisfying the invariant,
never returns `impossible` and preserves the invariant on
`yield`, then the loop never returns `impossible`, and a
successful loop ends in a state satisfying the invariant for the
empty list. -/
theorem forIn'_loop_preserves_ne {α β : Type}
    {P : List α → β → Prop}
    {step : α → β → DecodeResult (ForInStep β)}
    (hstep : ∀ (a : α) (as : List α) (b : β), P (a :: as) b →
      step a b ≠ .error .impossible ∧
        (∀ b', step a b = .ok (.yield b') → P as b') ∧
        ∀ b', step a b = .ok (.done b') → P [] b') :
    ∀ (as orig : List α) (prf : ∃ bs, bs ++ as = orig) (init : β),
      P as init →
      List.forIn'.loop orig (fun a _ b => step a b) as init prf ≠
          .error .impossible ∧
        ∀ final, List.forIn'.loop orig (fun a _ b => step a b) as
            init prf = .ok final → P [] final := by
  intro as
  induction as with
  | nil =>
    intro orig prf init hP
    constructor
    · simp [List.forIn'.loop, Except.pure_ok]
    · intro final h
      simp only [List.forIn'.loop, Except.pure_ok] at h
      cases h
      exact hP
  | cons a as ih =>
    intro orig prf init hP
    have hne := (hstep a as init hP).1
    have hpres := (hstep a as init hP).2.1
    have hdone := (hstep a as init hP).2.2
    constructor
    · simp only [List.forIn'.loop]
      cases hs : step a init with
      | error e =>
        simp only [Bind.bind, Except.bind_error]
        have he : e ≠ .impossible := by
          rintro rfl
          rw [hs] at hne
          exact hne rfl
        exact error_ne_impossible he
      | ok out =>
        cases out with
        | done b =>
          simp only [hs, Bind.bind, Except.bind]
          exact pure_ne_impossible _
        | yield b =>
          simp only [hs, Bind.bind, Except.bind]
          exact (ih orig _ b (hpres b hs)).1
    · intro final h
      simp only [List.forIn'.loop] at h
      cases hs : step a init with
      | error e =>
        simp only [hs, Bind.bind, Except.bind_error] at h
        cases h
      | ok out =>
        cases out with
        | done b =>
          have hd := hdone b hs
          simp only [hs, Bind.bind, Except.bind] at h
          cases h
          exact hd
        | yield b =>
          simp only [hs, Bind.bind, Except.bind] at h
          exact (ih orig _ b (hpres b hs)).2 final h

/-- `forIn` form of `forIn'_loop_preserves_ne`. -/
theorem forIn_preserves_ne {α β : Type} {xs : List α}
    {P : List α → β → Prop}
    {step : α → β → DecodeResult (ForInStep β)}
    (hstep : ∀ (a : α) (as : List α) (b : β), P (a :: as) b →
      step a b ≠ .error .impossible ∧
        (∀ b', step a b = .ok (.yield b') → P as b') ∧
        ∀ b', step a b = .ok (.done b') → P [] b')
    {init : β} (hinit : P xs init) :
    forIn xs init step ≠ .error .impossible ∧
      ∀ final, forIn xs init step = .ok final → P [] final :=
  forIn'_loop_preserves_ne hstep xs xs ⟨[], rfl⟩ init hinit

/-- Mapping a result cannot create `impossible`. -/
theorem bind_error_impossible_cases {m : DecodeResult α}
    {f : α → DecodeResult β} (h : (m >>= f) = .error .impossible) :
    m = .error .impossible ∨
      ∃ a, m = .ok a ∧ f a = .error .impossible := by
  cases m with
  | error e =>
    simp only [Bind.bind, Except.bind_error] at h
    have he : e = .impossible := Except.error.inj h
    subst he
    exact Or.inl rfl
  | ok a =>
    simp only [Bind.bind, Except.bind_ok] at h
    exact Or.inr ⟨a, rfl, h⟩

/-- Relational-free `forIn` over `List.forIn'.loop`: if every step
never returns `impossible`, neither does the loop. -/
theorem forIn'_loop_ne_impossible {α β : Type}
    {step : α → β → DecodeResult (ForInStep β)}
    (hstep : ∀ a b, step a b ≠ .error .impossible) :
    ∀ (as orig : List α) (prf : ∃ bs, bs ++ as = orig) (init : β),
      List.forIn'.loop orig (fun a _ b => step a b) as init prf ≠
        .error .impossible := by
  intro as
  induction as with
  | nil =>
    intro orig prf init
    simp [List.forIn'.loop, Except.pure_ok]
  | cons a as ih =>
    intro orig prf init
    simp only [List.forIn'.loop]
    cases hs : step a init with
    | error e =>
      simp only [Bind.bind, Except.bind]
      intro hh
      have he : e = .impossible := Except.error.inj hh
      exact hstep a init (by rw [hs, he])
    | ok out =>
      simp only [Bind.bind, Except.bind]
      cases out with
      | done s => simp [Except.pure_ok]
      | yield s => exact ih orig _ s

/-- If every step of a list `for` loop never returns `impossible`,
neither does the loop. -/
theorem forIn_ne_impossible {α β : Type} {xs : List α}
    {step : α → β → DecodeResult (ForInStep β)}
    (hstep : ∀ a b, step a b ≠ .error .impossible) (init : β) :
    forIn xs init step ≠ .error .impossible := by
  have h : List.forIn'.loop xs (fun a _ b => step a b) xs init
      ⟨[], rfl⟩ ≠ .error .impossible :=
    forIn'_loop_ne_impossible hstep xs xs ⟨[], rfl⟩ init
  exact h

/-- `forIn` over an array never returns `impossible` if no step
does. -/
theorem Bits.Cursor.readByte_ne (cursor : Bits.Cursor) :
    cursor.readByte ≠ .error .impossible := by
  unfold Bits.Cursor.readByte
  cases cursor.bytes[cursor.pos]? <;> simp

theorem Bits.Cursor.readBytes_ne (cursor : Bits.Cursor) (n : Nat) :
    cursor.readBytes n ≠ .error .impossible := by
  unfold Bits.Cursor.readBytes
  by_cases h : cursor.remaining < n <;> simp [h]

theorem Bits.Cursor.readUIntLE_ne (cursor : Bits.Cursor) (n : Nat) :
    cursor.readUIntLE n ≠ .error .impossible := by
  intro h
  simp only [Bits.Cursor.readUIntLE] at h
  cases hr : cursor.readBytes n with
  | error e =>
    simp only [hr] at h
    have he : e = .impossible := Except.error.inj h
    exact Bits.Cursor.readBytes_ne cursor n (by rw [hr, he])
  | ok p =>
    simp only [hr] at h
    cases h

theorem Bits.Cursor.skip_ne (cursor : Bits.Cursor) (n : Nat) :
    cursor.skip n ≠ .error .impossible := by
  unfold Bits.Cursor.skip
  by_cases h : cursor.remaining < n <;> simp [h]

/-- A successful `skip` advances the position by exactly the
skipped count, within the same bytes. -/
theorem Bits.Cursor.skip_ok {cursor : Bits.Cursor} {n : Nat}
    {cursor' : Bits.Cursor} (h : cursor.skip n = .ok cursor') :
    cursor' = { cursor with pos := cursor.pos + n } := by
  simp only [Bits.Cursor.skip] at h
  split at h
  · cases h
  · exact (Except.ok.inj h).symm

/-- A successful `skip` consumes at most the remaining bytes. -/
theorem Bits.Cursor.skip_ok_le {cursor : Bits.Cursor} {n : Nat}
    {cursor' : Bits.Cursor} (h : cursor.skip n = .ok cursor') :
    n ≤ cursor.bytes.size - cursor.pos := by
  simp only [Bits.Cursor.skip] at h
  split at h
  · cases h
  · have hrem : cursor.remaining = cursor.bytes.size - cursor.pos :=
      rfl
    omega

/-- A successful `readBytes` advances the position by exactly the
byte count, within the same bytes. -/
theorem Bits.Cursor.readBytes_ok {cursor : Bits.Cursor} {n : Nat}
    {bytesRead : ByteArray} {cursor' : Bits.Cursor}
    (h : cursor.readBytes n = .ok (bytesRead, cursor')) :
    cursor' = { cursor with pos := cursor.pos + n } := by
  simp only [Bits.Cursor.readBytes] at h
  split at h
  · cases h
  · simp only [Except.ok.injEq, Prod.mk.injEq] at h
    exact h.2.symm

/-- A successful read consumes at most the remaining bytes. -/
theorem Bits.Cursor.readBytes_ok_le {cursor : Bits.Cursor} {n : Nat}
    {p : ByteArray × Bits.Cursor}
    (h : cursor.readBytes n = .ok p) :
    n ≤ cursor.bytes.size - cursor.pos := by
  by_cases hcon : cursor.remaining < n
  · simp only [Bits.Cursor.readBytes, hcon, if_true] at h
    cases h
  · have hrem : cursor.remaining =
        cursor.bytes.size - cursor.pos := rfl
    omega

/-- A successful `readByte` consumes at least one remaining
byte. -/
theorem Bits.Cursor.readByte_ok_le {cursor : Bits.Cursor}
    {byte : UInt8} {cursor' : Bits.Cursor}
    (h : cursor.readByte = .ok (byte, cursor')) :
    1 ≤ cursor.bytes.size - cursor.pos := by
  simp only [Bits.Cursor.readByte] at h
  cases hbytes : cursor.bytes[cursor.pos]? with
  | none => simp [hbytes] at h
  | some b =>
    have hlt : cursor.pos < cursor.bytes.size :=
      (Array.getElem?_eq_some_iff.mp hbytes).1
    omega

/-- A successful `readUIntLE` advances the position by exactly the
byte count, within the same bytes. -/
theorem Bits.Cursor.readUIntLE_ok {cursor : Bits.Cursor} {n : Nat}
    {value : Nat} {cursor' : Bits.Cursor}
    (h : cursor.readUIntLE n = .ok (value, cursor')) :
    cursor' = { cursor with pos := cursor.pos + n } := by
  simp only [Bits.Cursor.readUIntLE] at h
  cases hrb : cursor.readBytes n with
  | error e =>
    simp only [hrb] at h
    cases h
  | ok p =>
    simp only [hrb] at h
    simp only [Except.ok.injEq, Prod.mk.injEq] at h
    rw [← h.2]
    exact Bits.Cursor.readBytes_ok hrb

/-- A successful `readUIntLE` consumes at most the remaining
bytes. -/
theorem Bits.Cursor.readUIntLE_ok_le {cursor : Bits.Cursor}
    {n : Nat} {value : Nat} {cursor' : Bits.Cursor}
    (h : cursor.readUIntLE n = .ok (value, cursor')) :
    n ≤ cursor.bytes.size - cursor.pos := by
  simp only [Bits.Cursor.readUIntLE] at h
  cases hrb : cursor.readBytes n with
  | error e =>
    simp only [hrb] at h
    cases h
  | ok p => exact Bits.Cursor.readBytes_ok_le hrb

/-- A successful `readByte` advances the position by one, within
the same bytes. -/
theorem Bits.Cursor.readByte_ok {cursor : Bits.Cursor}
    {byte : UInt8} {cursor' : Bits.Cursor}
    (h : cursor.readByte = .ok (byte, cursor')) :
    cursor' = { cursor with pos := cursor.pos + 1 } := by
  simp only [Bits.Cursor.readByte] at h
  cases hbytes : cursor.bytes[cursor.pos]? with
  | none => simp [hbytes] at h
  | some b =>
    simp only [hbytes] at h
    simp only [Except.ok.injEq, Prod.mk.injEq] at h
    exact h.2.symm

theorem Bits.ForwardBits.readBits_ne (r : Bits.ForwardBits)
    (n : Nat) : r.readBits n ≠ .error .impossible := by
  unfold Bits.ForwardBits.readBits
  by_cases h : r.bitPos + n > r.totalBits <;> simp [h]

/-- A successful `readBits n` advances `bitPos` by exactly `n`,
leaves the byte string (hence `totalBits`) unchanged, and stays in
bounds. -/
theorem Bits.ForwardBits.readBits_ok_bits {r : Bits.ForwardBits}
    {n v : Nat} {r' : Bits.ForwardBits}
    (h : r.readBits n = .ok (v, r')) :
    r'.bitPos = r.bitPos + n ∧ r'.totalBits = r.totalBits ∧
      r'.bitPos ≤ r'.totalBits := by
  unfold Bits.ForwardBits.readBits at h
  by_cases hle : r.bitPos + n > r.totalBits
  · simp [hle] at h
  · rw [ite_eq_right hle] at h
    obtain ⟨rfl, rfl⟩ := h
    refine ⟨rfl, rfl, ?_⟩
    show r.bitPos + n ≤ r.totalBits
    omega

/-- A successful `readBits n` returns a value below `2 ^ n`: it is
the `n`-bit field at `bitPos`. -/
theorem Bits.ForwardBits.readBits_ok_lt {r : Bits.ForwardBits}
    {n v : Nat} {r' : Bits.ForwardBits}
    (h : r.readBits n = .ok (v, r')) : v < 2 ^ n := by
  unfold Bits.ForwardBits.readBits at h
  by_cases hle : r.bitPos + n > r.totalBits
  · simp [hle] at h
  · rw [ite_eq_right hle] at h
    simp only [Except.ok.injEq, Prod.mk.injEq] at h
    rw [← h.1]
    exact bitFieldAt_lt r.bytes r.bitPos n

theorem Bits.BackwardBits.fromBytes_ne (stream : StreamKind)
    (bytes : ByteArray) :
    Bits.BackwardBits.fromBytes stream bytes ≠ .error .impossible := by
  unfold Bits.BackwardBits.fromBytes
  cases h : (if bytes.size = 0 then none else bytes[bytes.size - 1]?) with
  | none => simp
  | some b =>
    by_cases hb : b = 0 <;> simp [hb]

theorem Bits.BackwardBits.readValue_ne (r : Bits.BackwardBits)
    (n : Nat) : r.readValue n ≠ .error .impossible := by
  unfold Bits.BackwardBits.readValue
  by_cases h : r.remaining < n
  · simp [h]
  · simp [h, Except.pure_ok]

/-- A peek of `n` bits yields a value below `2 ^ n`: the field is
below `2 ^ avail`, and the final left shift reaches at most
`2 ^ n`. -/
theorem Bits.BackwardBits.peekValue_lt (r : Bits.BackwardBits)
    (n : Nat) : r.peekValue n < 2 ^ n := by
  have hfield := bitFieldAt_lt r.bytes
    (r.remaining - min n r.remaining) (min n r.remaining)
  have hdef : r.peekValue n =
      Bits.bitFieldAt r.bytes (r.remaining - min n r.remaining)
        (min n r.remaining) <<< (n - min n r.remaining) := rfl
  rw [hdef, Nat.shiftLeft_eq]
  have hpos : (0 : Nat) < 2 ^ (n - min n r.remaining) :=
    Nat.pow_pos (by decide)
  calc Bits.bitFieldAt r.bytes (r.remaining - min n r.remaining)
          (min n r.remaining) * 2 ^ (n - min n r.remaining)
      < 2 ^ (min n r.remaining) * 2 ^ (n - min n r.remaining) :=
        Nat.mul_lt_mul_of_pos_right hfield hpos
    _ = 2 ^ n := by
        rw [← Nat.pow_add]
        congr 1
        omega

/-- A successful `readValue n` returns a value below `2 ^ n`. -/
theorem Bits.BackwardBits.readValue_ok_lt (r : Bits.BackwardBits)
    (n : Nat) {v : Nat} {r' : Bits.BackwardBits}
    (h : r.readValue n = .ok (v, r')) : v < 2 ^ n := by
  unfold Bits.BackwardBits.readValue at h
  by_cases hlt : r.remaining < n
  · simp [hlt] at h
  · rw [ite_eq_right hlt] at h
    simp only [Except.pure_ok, Except.ok.injEq, Prod.mk.injEq] at h
    rw [← h.1]
    exact Bits.BackwardBits.peekValue_lt r n

theorem Bits.BackwardBits.readValuePad_ne (r : Bits.BackwardBits)
    (n : Nat) :
    r.readValuePad n ≠ .error .impossible := by
  unfold Bits.BackwardBits.readValuePad
  simp [Except.pure_ok]

/-- A successful `readValuePad n` returns a value below `2 ^ n`. -/
theorem Bits.BackwardBits.readValuePad_ok_lt (r : Bits.BackwardBits)
    (n : Nat) {v : Nat} {r' : Bits.BackwardBits}
    (h : r.readValuePad n = .ok (v, r')) : v < 2 ^ n := by
  unfold Bits.BackwardBits.readValuePad at h
  simp only [Except.pure_ok, Except.ok.injEq, Prod.mk.injEq] at h
  rw [← h.1]
  exact Bits.BackwardBits.peekValue_lt r n

/-! ### Execution -/

theorem Execution.resolveOffset_ne (reps : Execution.Reps)
    (literalLength offsetValue : Nat) :
    Execution.resolveOffset reps literalLength offsetValue ≠
      .error .impossible := by
  unfold Execution.resolveOffset
  by_cases h0 : (offsetValue == 0) = true
  · simp only [h0, ite_true, Bind.bind]
    exact error_ne_impossible (by decide)
  · rw [ite_eq_right h0]
    by_cases h3 : offsetValue > 3
    · simp only [h3, ite_true]
      exact pure_ne_impossible _
    · rw [ite_eq_right h3]
      by_cases h1 : offsetValue - 1 + (if literalLength == 0 then 1
          else 0) = 0
      · simp only [h1]
        exact pure_ne_impossible _
      · by_cases h2 : offsetValue - 1 + (if literalLength == 0 then 1
            else 0) = 1
        · simp only [h2]
          exact pure_ne_impossible _
        · by_cases h3' : offsetValue - 1 + (if literalLength == 0
              then 1 else 0) = 2
          · simp only [h3']
            exact pure_ne_impossible _
          · obtain ⟨k, hk⟩ : ∃ k, offsetValue - 1 +
                (if literalLength == 0 then 1 else 0) = k + 3 :=
              ⟨offsetValue - 1 + (if literalLength == 0 then 1
                else 0) - 3, by omega⟩
            rw [hk]
            by_cases hc : (reps.repeatOffset1 == 0 ||
                reps.repeatOffset1 - 1 == 0) = true
            · simp only [hc, ite_true, throw_eq_error, Bind.bind,
                Except.bind_error]
              exact error_ne_impossible
                (show DecodeError.repeatOffsetUnderflow ≠ .impossible by
                  decide)
            · simp only [hc]
              exact pure_ne_impossible _

/-- Dictionary bytes never exceed the total external size. -/
theorem externalSize_dictSize_le (external : ExternalSize) :
    external.dictSize <= external.size := by
  cases external with
  | dictionary size => exact Nat.le_refl _
  | window size => exact Nat.zero_le _

/-- The external size of a history never exceeds the number of
history bytes. -/
theorem externalSize_size_le (externalHistory : ExternalHistory) :
    externalHistory.externalSize.size <=
      externalHistory.bytes.size := by
  cases externalHistory with
  | dictionary content =>
    simp [ExternalHistory.externalSize, ExternalHistory.bytes,
      ExternalSize.size]
  | window bytes =>
    simp [ExternalHistory.externalSize, ExternalHistory.bytes,
      ExternalSize.size]

theorem Execution.checkOffset_ne (cfg : DecoderConfig)
    (externalHistory : ExternalHistory)
    (offset windowSize prefixSize blockStartSize : Nat) :
    Execution.checkOffset cfg externalHistory offset windowSize
        prefixSize blockStartSize ≠
      .error .impossible := by
  unfold Execution.checkOffset
  by_cases hw : offset <= windowSize
  · by_cases hh : offset >
        prefixSize + externalHistory.externalSize.size
    · simp only [hw, hh, ite_true, Bind.bind]
      exact error_ne_impossible (by decide)
    · simp only [hw, hh, ite_true, ite_false]
      exact pure_ne_impossible _
  · by_cases hh : offset >
        prefixSize + externalHistory.externalSize.size
    · simp only [hw, hh, ite_false, ite_true, Bind.bind]
      exact error_ne_impossible (by decide)
    · by_cases hd : prefixSize < windowSize && prefixSize < offset &&
          offset <= prefixSize + externalHistory.externalSize.dictSize
      · simp only [hw, hh, hd, ite_false, ite_true]
        exact pure_ne_impossible _
      · by_cases ha : (!cfg.offsetAllowed
            { offset, windowSize, prefixSize, blockStartSize,
              external := externalHistory.externalSize }) = true
        · simp only [hw, hh, hd, ha, ite_false, ite_true, Bind.bind]
          exact error_ne_impossible (by decide)
        · simp only [hw, hh, hd, ha, ite_false, Bind.bind]
          exact pure_ne_impossible _

/-- A successful offset check bounds the offset by the prefix
plus the history bytes (the external size used in the check
never exceeds that, by `externalSize_size_le`). -/
theorem Execution.checkOffset_ok_le {cfg : DecoderConfig}
    {externalHistory : ExternalHistory}
    {offset windowSize prefixSize blockStartSize : Nat}
    (h : Execution.checkOffset cfg externalHistory offset windowSize
      prefixSize blockStartSize = .ok ()) :
    offset <= prefixSize + externalHistory.bytes.size := by
  have hdle := externalSize_dictSize_le externalHistory.externalSize
  have hsize := externalSize_size_le externalHistory
  by_cases hw : offset <= windowSize
  · by_cases hh : offset >
        prefixSize + externalHistory.externalSize.size
    · simp only [Execution.checkOffset, hw, hh] at h
      cases h
    · omega
  · by_cases hh : offset >
        prefixSize + externalHistory.externalSize.size
    · simp only [Execution.checkOffset, hw, hh] at h
      cases h
    · by_cases hd : prefixSize < windowSize && prefixSize < offset &&
          offset <= prefixSize + externalHistory.externalSize.dictSize
      · simp only [Bool.and_eq_true, decide_eq_true_eq] at hd
        omega
      · omega

/-- Literal byte at `litPos + i` is present when the sequence's
literals fit in the literals section. -/
theorem Monotonicity.execStep_ne {cfg : DecoderConfig}
    {windowSize blockMax : Nat} {externalHistory : ExternalHistory}
    {prefixHistory literals : ByteArray}
    {seq : Sequences.Sequence}
    {st : Array UInt8 × Nat × Execution.Reps}
    (hst : st.2.1 ≤ literals.size) :
    Monotonicity.execStep cfg windowSize blockMax externalHistory
        prefixHistory literals seq st ≠ .error .impossible := by
  intro h
  obtain ⟨output, litPos, reps⟩ := st
  simp only [Monotonicity.execStep] at h
  by_cases hlit : litPos + seq.literalLength > literals.size
  · simp [throw_eq_error, hlit, Bind.bind, Except.bind] at h
  · rw [ite_eq_right (by simpa using hlit : ¬ (litPos +
        seq.literalLength > literals.size))] at h
    by_cases hlit2 : output.size + seq.literalLength > blockMax
    · rw [if_pos hlit2] at h
      cases h
    rw [if_neg hlit2] at h
    rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
    · exact Execution.resolveOffset_ne reps seq.literalLength
        seq.offsetValue hsub
    · obtain ⟨offset, reps'⟩ := p
      by_cases hoff : offset = 0
      · subst hoff
        simp [throw_eq_error, Bind.bind, Except.bind] at h
      · rw [ite_eq_right (by
          have hoffb : (offset == 0) = false := by simp [hoff]
          simp [hoffb] : ¬ ((offset == 0) = true))] at h
        rcases bind_error_impossible_cases h with hsub |
          ⟨u, hcheck, h⟩
        · exact (Execution.checkOffset_ne _ _ _ _ _ _) hsub
        · -- The match loop: the checked offset always finds a byte.
          have hpos : 0 < offset := Nat.pos_of_ne_zero hoff
          have hle := Execution.checkOffset_ok_le hcheck
          have hbound : offset ≤ externalHistory.bytes.size +
              prefixHistory.size + (output ++ (literals.extract litPos (litPos + seq.literalLength)).data).size := by
            have hsize := externalSize_size_le externalHistory
            omega
          have hne : (forIn [:seq.matchLength] (output ++ (literals.extract litPos (litPos + seq.literalLength)).data)
              (fun _ cur => match
                (if offset ≤ cur.size then cur[cur.size - offset]?
                else if offset ≤ cur.size + prefixHistory.size then
                  prefixHistory.data[prefixHistory.size -
                    (offset - cur.size)]?
                else externalHistory.bytes.data[
                  externalHistory.bytes.size -
                    (offset - cur.size - prefixHistory.size)]?) with
                | some byte => pure (ForInStep.yield (cur.push byte))
                | _ => (throw DecodeError.impossible :
                    DecodeResult (ForInStep (Array UInt8))))) ≠
                .error .impossible := by
            rw [Std.Legacy.Range.forIn_eq_forIn_range']
            obtain ⟨hne, -⟩ := forIn_preserves_ne
              (P := fun _ cur => offset ≤
                externalHistory.bytes.size + prefixHistory.size +
                  cur.size)
              (step := fun _ cur => match
                (if offset ≤ cur.size then cur[cur.size - offset]?
                else if offset ≤ cur.size + prefixHistory.size then
                  prefixHistory.data[prefixHistory.size -
                    (offset - cur.size)]?
                else externalHistory.bytes.data[
                  externalHistory.bytes.size -
                    (offset - cur.size - prefixHistory.size)]?) with
                | some byte => pure (ForInStep.yield (cur.push byte))
                | _ => (throw DecodeError.impossible :
                    DecodeResult (ForInStep (Array UInt8))))
              (by
                intro i as cur hP
                refine ⟨?_, ?_, ?_⟩
                · cases hget : (if offset ≤ cur.size then
                      cur[cur.size - offset]?
                    else if offset ≤ cur.size +
                        prefixHistory.size then
                      prefixHistory.data[prefixHistory.size -
                        (offset - cur.size)]?
                    else externalHistory.bytes.data[
                      externalHistory.bytes.size -
                        (offset - cur.size -
                          prefixHistory.size)]?) with
                  | some byte => exact pure_ne_impossible _
                  | none =>
                    exfalso
                    by_cases hb1 : offset ≤ cur.size
                    · rw [if_pos hb1] at hget
                      have hnone :=
                        Array.getElem?_eq_none_iff.mp hget
                      omega
                    · by_cases hb2 : offset ≤ cur.size +
                          prefixHistory.size
                      · rw [if_neg hb1, if_pos hb2] at hget
                        have hnone :=
                          Array.getElem?_eq_none_iff.mp hget
                        have hsz : prefixHistory.data.size =
                            prefixHistory.size := rfl
                        omega
                      · rw [if_neg hb1, if_neg hb2] at hget
                        have hnone :=
                          Array.getElem?_eq_none_iff.mp hget
                        have hsz : externalHistory.bytes.data.size =
                            externalHistory.bytes.size := rfl
                        have hsz2 : prefixHistory.data.size =
                            prefixHistory.size := rfl
                        omega
                · intro b' hb'
                  cases hget : (if offset ≤ cur.size then
                      cur[cur.size - offset]?
                    else if offset ≤ cur.size +
                        prefixHistory.size then
                      prefixHistory.data[prefixHistory.size -
                        (offset - cur.size)]?
                    else externalHistory.bytes.data[
                      externalHistory.bytes.size -
                        (offset - cur.size -
                          prefixHistory.size)]?) with
                  | some byte =>
                    simp only [hget, Except.pure_ok] at hb'
                    injection hb' with hb'
                    injection hb' with hb'
                    subst hb'
                    simp only [Array.size_push]
                    omega
                  | none =>
                    rw [hget] at hb'
                    cases hb'
                · intro b' hb'
                  cases hget : (if offset ≤ cur.size then
                      cur[cur.size - offset]?
                    else if offset ≤ cur.size +
                        prefixHistory.size then
                      prefixHistory.data[prefixHistory.size -
                        (offset - cur.size)]?
                    else externalHistory.bytes.data[
                      externalHistory.bytes.size -
                        (offset - cur.size -
                          prefixHistory.size)]?) with
                  | some byte =>
                    simp only [hget, Except.pure_ok] at hb'
                    cases hb'
                  | none =>
                    rw [hget] at hb'
                    cases hb')
              hbound
            exact hne
          by_cases hmatch : (output ++ (literals.extract litPos
                (litPos + seq.literalLength)).data).size +
              seq.matchLength > blockMax
          · rw [if_pos hmatch] at h
            cases h
          rw [if_neg hmatch] at h
          rcases bind_error_impossible_cases h with hsub | ⟨w, hw, h⟩
          · exact hne hsub
          · cases h

/-- A successful sequence step keeps the consumed literals within
the literals section. -/
theorem Monotonicity.execStep_yield_litPos {cfg : DecoderConfig}
    {windowSize blockMax : Nat} {externalHistory : ExternalHistory}
    {prefixHistory literals : ByteArray}
    {seq : Sequences.Sequence}
    {st st' : Array UInt8 × Nat × Execution.Reps}
    (h : Monotonicity.execStep cfg windowSize blockMax externalHistory
      prefixHistory literals seq st = .ok (.yield st')) :
    st'.2.1 ≤ literals.size := by
  obtain ⟨output, litPos, reps⟩ := st
  simp only [Monotonicity.execStep] at h
  by_cases hlit : litPos + seq.literalLength > literals.size
  · simp [throw_eq_error, hlit, Bind.bind, Except.bind] at h
  · rw [ite_eq_right (by simpa using hlit : ¬ (litPos +
        seq.literalLength > literals.size))] at h
    have hfit : litPos + seq.literalLength ≤ literals.size := by omega
    by_cases hlit2 : output.size + seq.literalLength > blockMax
    · rw [if_pos hlit2] at h
      cases h
    rw [if_neg hlit2] at h
    obtain ⟨p, -, h⟩ := bind_ok_cases h
    obtain ⟨offset, reps'⟩ := p
    by_cases hoff : offset = 0
    · subst hoff
      simp [throw_eq_error, Bind.bind, Except.bind] at h
    · rw [ite_eq_right (by
          have hoffb : (offset == 0) = false := by simp [hoff]
          simp [hoffb] : ¬ ((offset == 0) = true))] at h
      obtain ⟨u, -, h⟩ := bind_ok_cases h
      by_cases hmatch : (output ++ (literals.extract litPos
            (litPos + seq.literalLength)).data).size +
          seq.matchLength > blockMax
      · rw [if_pos hmatch] at h
        cases h
      rw [if_neg hmatch] at h
      obtain ⟨output'', -, h⟩ := bind_ok_cases h
      obtain ⟨output2, litPos2, reps2⟩ := st'
      simp only [Except.pure_ok] at h
      injection h with h
      obtain ⟨rfl, rfl, rfl⟩ := h
      exact hfit

/-- A successful sequence step always yields (never finishes). -/
theorem Monotonicity.execStep_ok_yield {cfg : DecoderConfig}
    {windowSize blockMax : Nat} {externalHistory : ExternalHistory}
    {prefixHistory literals : ByteArray}
    {seq : Sequences.Sequence}
    {st : Array UInt8 × Nat × Execution.Reps}
    {out : ForInStep (Array UInt8 × Nat × Execution.Reps)}
    (h : Monotonicity.execStep cfg windowSize blockMax externalHistory
      prefixHistory literals seq st = .ok out) :
    ∃ st', out = .yield st' := by
  obtain ⟨output, litPos, reps⟩ := st
  simp only [Monotonicity.execStep] at h
  by_cases hlit : litPos + seq.literalLength > literals.size
  · simp [throw_eq_error, hlit, Bind.bind, Except.bind] at h
  · rw [ite_eq_right (by simpa using hlit : ¬ (litPos +
        seq.literalLength > literals.size))] at h
    by_cases hlit2 : output.size + seq.literalLength > blockMax
    · rw [if_pos hlit2] at h
      cases h
    rw [if_neg hlit2] at h
    obtain ⟨p, -, h⟩ := bind_ok_cases h
    obtain ⟨offset, reps'⟩ := p
    by_cases hoff : offset = 0
    · subst hoff
      simp [throw_eq_error, Bind.bind, Except.bind] at h
    · rw [ite_eq_right (by
          have hoffb : (offset == 0) = false := by simp [hoff]
          simp [hoffb] : ¬ ((offset == 0) = true))] at h
      obtain ⟨u, -, h⟩ := bind_ok_cases h
      by_cases hmatch : (output ++ (literals.extract litPos
            (litPos + seq.literalLength)).data).size +
          seq.matchLength > blockMax
      · rw [if_pos hmatch] at h
        cases h
      rw [if_neg hmatch] at h
      obtain ⟨output'', -, h⟩ := bind_ok_cases h
      simp only [Except.pure_ok] at h
      cases h
      exact ⟨_, rfl⟩

theorem Execution.executeSequences_ne {cfg : DecoderConfig}
    {windowSize blockMax : Nat} {externalHistory : ExternalHistory}
    {prefixHistory literals : ByteArray}
    {seqs : Array Sequences.Sequence} {reps : Execution.Reps} :
    Execution.executeSequences cfg windowSize blockMax externalHistory
        prefixHistory literals seqs reps ≠ .error .impossible := by
  rw [Monotonicity.executeSequences_eq]
  apply bind_ne_impossible_of_ok
  · -- The sequence loop, with the literals-consumed invariant.
    have hmain : (forIn seqs (#[], 0, reps)
        (fun seq st => Monotonicity.execStep cfg windowSize blockMax
          externalHistory prefixHistory literals seq st)) ≠
          .error .impossible ∧
        ∀ final, (forIn seqs (#[], 0, reps)
        (fun seq st => Monotonicity.execStep cfg windowSize blockMax
          externalHistory prefixHistory literals seq st)) =
          .ok final → final.2.1 ≤ literals.size := by
      have h := forIn_preserves_ne
        (P := fun _ st => st.2.1 ≤ literals.size)
        (step := fun seq st => Monotonicity.execStep cfg windowSize
          blockMax externalHistory prefixHistory literals seq st)
        (xs := seqs.toList)
        (by
          intro seq as st hP
          refine ⟨?_, ?_, ?_⟩
          · exact Monotonicity.execStep_ne hP
          · intro b' hb'
            exact Monotonicity.execStep_yield_litPos hb'
          · intro b' hb'
            exfalso
            obtain ⟨st'', hEq⟩ :=
              Monotonicity.execStep_ok_yield hb'
            cases hEq) (init :=
          (#[], 0, reps)) (by simp)
      have h' : (forIn seqs.toList (#[], 0, reps)
          (fun seq st => Monotonicity.execStep cfg windowSize blockMax
            externalHistory prefixHistory literals seq st)) ≠
            .error .impossible ∧ _ := h
      rw [Array.forIn_toList] at h'
      exact h'
    exact hmain.1
  · intro st _
    split
    · exact error_ne_impossible (by decide)
    · exact pure_ne_impossible _
/-! ### FSE -/

/-- A state is in range for a table when the table has an entry
for it (any state is in range for `.rle`, which ignores it). -/
def Fse.Table.StateInRange (table : Fse.Table) (state : Nat) : Prop :=
  match table with
  | .rle _ => True
  | .normal _ entries => state < entries.size

theorem Fse.Table.entry_ne (table : Fse.Table)
    (hwf : table.WellFormed) (state : Nat)
    (hstate : Fse.Table.StateInRange table state) :
    table.entry state ≠ .error .impossible := by
  cases table with
  | rle _ => exact pure_ne_impossible _
  | normal log entries =>
    have hlt : state < entries.size := hstate
    have heq : (Fse.Table.normal log entries).entry state =
        .ok entries[state] := by
      simp [Fse.Table.entry, Array.getElem?_eq_getElem hlt]
    rw [heq]
    exact pure_ne_impossible _

/-- Bounds on an entry fetched from a well-formed table at an
in-range state: its bit count fits a reader read, and its next
state (baseline plus any `numBits`-bit value) stays in range. -/
theorem Fse.Table.entry_ok_bounds (table : Fse.Table)
    (hwf : table.WellFormed) (state : Nat)
    (hstate : Fse.Table.StateInRange table state) {entry : Fse.Entry}
    (h : table.entry state = .ok entry) :
    entry.numBits ≤ 57 ∧
      ∀ (log : Nat) (entries : Array Fse.Entry),
        table = .normal log entries →
          entry.baseline + (2 ^ entry.numBits - 1) < entries.size := by
  cases table with
  | rle symbol =>
    cases h
    refine ⟨by simp, ?_⟩
    intro log entries hh
    cases hh
  | normal log entries =>
    have hlt : state < entries.size := hstate
    have heq : (Fse.Table.normal log entries).entry state =
        .ok entries[state] := by
      simp [Fse.Table.entry, Array.getElem?_eq_getElem hlt]
    rw [heq] at h
    obtain rfl : entries[state] = entry := Except.ok.inj h
    obtain ⟨hlog, -, hbound⟩ := hwf
    have h57 : log ≤ 57 := hlog
    have hb := hbound state hlt
    refine ⟨by omega, ?_⟩
    intro log' entries' hh
    cases hh
    exact hb.2

/-- The next state from an entry and a padded read stays in
range: the read value fits the entry's bit count. -/
theorem Fse.Table.nextState_inRange (table : Fse.Table)
    (hwf : table.WellFormed) {state : Nat}
    (hstate : Fse.Table.StateInRange table state)
    {entry : Fse.Entry} (hentry : table.entry state = .ok entry)
    {r : Bits.BackwardBits} {v : Nat} {r' : Bits.BackwardBits}
    (hrv : r.readValuePad entry.numBits = .ok (v, r')) :
    Fse.Table.StateInRange table (entry.baseline + v) := by
  cases table with
  | rle symbol => trivial
  | normal log entries =>
    have hlt : v < 2 ^ entry.numBits :=
      Bits.BackwardBits.readValuePad_ok_lt r entry.numBits hrv
    have hb : entry.baseline + (2 ^ entry.numBits - 1) <
        entries.size :=
      (Fse.Table.entry_ok_bounds _ hwf _ hstate hentry).2 log
        entries rfl
    have hpos : 0 < 2 ^ entry.numBits := Nat.pow_pos (by decide)
    show entry.baseline + v < entries.size
    omega

/-- The symbol of an entry fetched for a symbol type is one of
that type's codes. -/
theorem Sequences.SymbolType.entry_ok_symbol
    (symbolType : Sequences.SymbolType) (table : Fse.Table)
    (hwf : symbolType.WellFormedTable table) (state : Nat)
    (hstate : Fse.Table.StateInRange table state) {entry : Fse.Entry}
    (h : table.entry state = .ok entry) :
    entry.symbol < symbolType.numCodes := by
  cases table with
  | rle symbol =>
    cases h
    exact hwf.2
  | normal log entries =>
    have hlt : state < entries.size := hstate
    have heq : (Fse.Table.normal log entries).entry state =
        .ok entries[state] := by
      simp [Fse.Table.entry, Array.getElem?_eq_getElem hlt]
    rw [heq] at h
    obtain rfl : entries[state] = entry := Except.ok.inj h
    exact hwf.2 state hlt

/-- Fold helper for `Fse.probPoints`. -/
theorem list_foldl_add_natAbs (init : Nat) (l : List Int) :
    List.foldl (fun b a => b + a.natAbs) init l =
      init + (l.map Int.natAbs).sum := by
  induction l generalizing init with
  | nil => simp
  | cons a l ih => simp [ih, Nat.add_assoc]

/-- `Fse.probPoints` is the sum of absolute frequencies. -/
theorem Fse.probPoints_eq_sum (freqs : List Int) :
    Fse.probPoints freqs = (freqs.map Int.natAbs).sum := by
  induction freqs with
  | nil => simp [Fse.probPoints]
  | cons f fs ih => simp [Fse.probPoints, ih, list_foldl_add_natAbs]

/-- Absolute frequencies over `zipIdx` agree with those over the
list itself, whatever the starting index. -/
theorem zipIdx_points_sum (freqs : List Int) (start : Nat) :
    ((freqs.zipIdx start).map (fun p => p.fst.natAbs)).sum =
      (freqs.map Int.natAbs).sum := by
  induction freqs generalizing start with
  | nil => simp
  | cons f fs ih => simp [ih]

/-- Masking with `2 ^ k - 1` stays below `2 ^ k`. -/
theorem step_coprime_two_pow {a : Nat} (ha : 5 ≤ a) :
    Nat.Coprime (2 ^ a / 2 + 2 ^ a / 8 + 3) (2 ^ a) := by
  obtain ⟨a', rfl⟩ : ∃ a', a = a' + 5 := ⟨a - 5, by omega⟩
  have hS : 2 ^ (a' + 5) = 32 * 2 ^ a' := by
    rw [Nat.pow_add, show (2 : Nat) ^ 5 = 32 from by decide,
      Nat.mul_comm]
  have hodd : (2 ^ (a' + 5) / 2 + 2 ^ (a' + 5) / 8 + 3) % 2 = 1 := by
    rw [hS]
    omega
  have hcop2 : Nat.Coprime
      (2 ^ (a' + 5) / 2 + 2 ^ (a' + 5) / 8 + 3) 2 := by
    rw [Nat.coprime_iff_gcd_eq_one, Nat.gcd_comm, Nat.gcd_rec, hodd]
    exact Nat.gcd_one_left _
  exact hcop2.pow_right _

/-- Repeatedly adding a step coprime to `S` modulo `S` never
revisits a residue: equal residues at two indices force the
indices to agree modulo `S`. -/
theorem orbit_inj {S step start i j : Nat}
    (hcop : Nat.Coprime step S)
    (h : (start + i * step) % S = (start + j * step) % S) :
    i % S = j % S := by
  have key : ∀ i j : Nat, i ≤ j →
      (start + i * step) % S = (start + j * step) % S →
      S ∣ (j - i) := by
    intro i j hij h
    have h0 : ((start + j * step) - (start + i * step)) % S = 0 :=
      Nat.sub_mod_eq_zero_of_mod_eq h.symm
    have hsub : (start + j * step) - (start + i * step) =
        (j - i) * step := by
      rw [Nat.sub_mul]
      omega
    rw [hsub] at h0
    exact hcop.symm.dvd_of_dvd_mul_right (Nat.dvd_of_mod_eq_zero h0)
  rcases Nat.le_total i j with hle | hle
  · have hdvd := key i j hle h
    have hmod : j % S = ((j - i) + i) % S :=
      congrArg (· % S) (Nat.sub_add_cancel hle).symm
    rw [Nat.add_mod, (Nat.dvd_iff_mod_eq_zero).mp hdvd,
      Nat.zero_add, Nat.mod_mod] at hmod
    exact hmod.symm
  · have hdvd := key j i hle h.symm
    have hmod : i % S = ((i - j) + j) % S :=
      congrArg (· % S) (Nat.sub_add_cancel hle).symm
    rw [Nat.add_mod, (Nat.dvd_iff_mod_eq_zero).mp hdvd,
      Nat.zero_add, Nat.mod_mod] at hmod
    exact hmod

/-- The residues visited by the spread step over a full cycle are
all distinct. -/
theorem orbit_nodup {S step start : Nat}
    (hcop : Nat.Coprime step S) :
    ((List.range S).map
      (fun k => (start + k * step) % S)).Nodup := by
  have aux : ∀ n : Nat, n ≤ S →
      ((List.range n).map
        (fun k => (start + k * step) % S)).Nodup := by
    intro n
    induction n with
    | zero => simp
    | succ n ih =>
      intro hn
      rw [List.range_succ, List.map_append]
      rw [List.nodup_append]
      refine ⟨ih (by omega), by simp, ?_⟩
      intro x hx y hy
      obtain ⟨i, hi, rfl⟩ := List.mem_map.mp hx
      have hi2 : i < n := List.mem_range.mp hi
      have hy2 : y = (start + n * step) % S := by
        simpa using hy
      intro hEq
      have hEq2 : (start + i * step) % S =
          (start + n * step) % S := hEq.trans hy2
      have hmod := orbit_inj hcop hEq2
      have hiS : i % S = i := Nat.mod_eq_of_lt (by omega)
      have hnS : n % S = n := Nat.mod_eq_of_lt (by omega)
      rw [hiS, hnS] at hmod
      omega
  exact aux S (Nat.le_refl S)

/-- Over a full cycle, the spread step from any start reaches every
residue, in particular `0`. -/
theorem orbit_surj {S step start : Nat}
    (hcop : Nat.Coprime step S) (hS : 0 < S) (y : Nat) (hy : y < S) :
    ∃ k < S, (start + k * step) % S = y := by
  by_cases h0 : y ∈ (List.range S).map
      (fun k => (start + k * step) % S)
  · obtain ⟨k, hk, hEq⟩ := List.mem_map.mp h0
    exact ⟨k, List.mem_range.mp hk, hEq⟩
  · exfalso
    have hsub : (List.range S).map
        (fun k => (start + k * step) % S) ⊆
        (List.range S).erase y := by
      intro z hz
      obtain ⟨k, hk, rfl⟩ := List.mem_map.mp hz
      refine (List.mem_erase_of_ne ?_).mpr
        (List.mem_range.mpr (Nat.mod_lt _ hS))
      intro hEq
      apply h0
      rw [← hEq]
      exact hz
    have hle := (orbit_nodup hcop).length_le_of_subset hsub
    simp only [List.length_map, List.length_range] at hle
    rw [List.length_erase_of_mem (List.mem_range.mpr hy)] at hle
    simp only [List.length_range] at hle
    omega

/-- Indices in a `zipIdx` are in bounds for the original list. -/
theorem zipIdx_snd_lt (freqs : List Int) :
    ∀ p ∈ freqs.zipIdx, p.snd < freqs.length := by
  have aux : ∀ (l : List Int) (start : Nat), ∀ p ∈ l.zipIdx start,
      p.snd < start + l.length := by
    intro l
    induction l with
    | nil => intro start p hp; cases hp
    | cons f fs ih =>
      intro start p hp
      have h1 : (f :: fs).zipIdx start =
          (f, start) :: fs.zipIdx (start + 1) := by
        simp [List.zipIdx]
      rw [h1] at hp
      rcases List.mem_cons.mp hp with rfl | hp2
      · simp
      · have h2 := ih (start + 1) p hp2
        simp only [List.length_cons]
        omega
  intro p hp
  have h := aux freqs 0 p hp
  simpa using h

/-- First components in a `zipIdx` are members of the original
list. -/
theorem zipIdx_fst_mem (freqs : List Int) :
    ∀ p ∈ freqs.zipIdx, p.fst ∈ freqs := by
  have aux : ∀ (l : List Int) (start : Nat), ∀ p ∈ l.zipIdx start,
      p.fst ∈ l := by
    intro l
    induction l with
    | nil => intro start p hp; cases hp
    | cons f fs ih =>
      intro start p hp
      have h1 : (f :: fs).zipIdx start =
          (f, start) :: fs.zipIdx (start + 1) := by
        simp [List.zipIdx]
      rw [h1] at hp
      rcases List.mem_cons.mp hp with rfl | hp2
      · simp
      · exact List.mem_cons_of_mem _ (ih (start + 1) p hp2)
  exact aux freqs 0

/-- Counting `-1` entries over a `zipIdx` agrees with counting
them over the original list. -/
theorem range'_shift (s n step : Nat) :
    List.range' (s + step) n step =
      (List.range' s n step).map (· + step) := by
  induction n generalizing s with
  | zero => simp
  | succ n ih =>
    rw [List.range'_succ, List.range'_succ, List.map_cons, ih]

/-- `range (n + 1)` as a head followed by successors. -/
theorem range_succ_cons (n : Nat) :
    List.range (n + 1) = 0 :: (List.range n).map (· + 1) := by
  rw [List.range_eq_range', List.range'_succ,
    show List.range' 1 n 1 = (List.range n).map (· + 1) from by
      rw [List.range_eq_range']
      exact range'_shift 0 n 1]

/-- Counting filled cells of a list by index. -/
theorem countP_isSome_list (l : List (Option Nat)) :
    l.countP Option.isSome =
      (List.range l.length).countP
        (fun i => (l[i]?.bind id).isSome) := by
  induction l with
  | nil => simp
  | cons c l ih =>
    rw [List.countP_cons, List.length_cons, range_succ_cons,
      List.countP_cons, List.countP_map, ih]
    have h0 : ((c :: l)[0]?.bind id).isSome = c.isSome := rfl
    rw [h0]
    have hcongr : List.countP
        ((fun i => ((c :: l)[i]?.bind id).isSome) ∘ (· + 1))
        (List.range l.length) =
        List.countP (fun i => (l[i]?.bind id).isSome)
          (List.range l.length) := by
      apply List.countP_congr
      intro i _
      simp [List.getElem?_cons_succ]
    rw [hcongr]

/-- Counting filled cells of an array by index. -/
theorem countP_isSome_array (a : Array (Option Nat)) :
    a.toList.countP Option.isSome =
      (List.range a.size).countP
        (fun i => (a[i]?.bind id).isSome) := by
  have h := countP_isSome_list a.toList
  rw [Array.length_toList] at h
  have hcongr : (List.range a.size).countP
      (fun i => (a.toList[i]?.bind id).isSome) =
      (List.range a.size).countP
        (fun i => (a[i]?.bind id).isSome) := by
    apply List.countP_congr
    intro i _
    rw [Array.getElem?_toList]
  rw [← hcongr]
  exact h

/-- If at least the indices of a duplicate-free list are all
filled, the filled count is at least the list's length. -/
theorem filled_of_countP_eq {a : Array (Option Nat)} {i : Nat}
    (h : a.toList.countP Option.isSome = a.size) (hi : i < a.size) :
    ∃ s, a[i]? = some (some s) := by
  rw [countP_isSome_array] at h
  have hall := List.countP_eq_length.mp
    (show (List.range a.size).countP
        (fun i => (a[i]?.bind id).isSome) =
      (List.range a.size).length by
      rw [List.length_range]; exact h) i (List.mem_range.mpr hi)
  cases hget : a[i]? with
  | none => simp [hget] at hall
  | some c =>
    cases c with
    | none => simp [hget] at hall
    | some s => exact ⟨s, rfl⟩

/-- Setting an empty cell to a symbol raises the filled count
by one. -/
theorem countP_isSome_set {a : Array (Option Nat)} {i : Nat}
    (hi : i < a.size) (s : Nat) (hcell : a[i]? = some none) :
    (a.set i (some s) hi).toList.countP Option.isSome =
      a.toList.countP Option.isSome + 1 := by
  rw [Array.toList_set, List.countP_set (by
    have : a.toList.length = a.size := by simp
    omega)]
  have h1 : a.toList[i] = none := by
    have h2 : a[i]? = some a[i] :=
      Array.getElem?_eq_some_getElem a i hi
    rw [hcell] at h2
    have h3 : a[i] = none := by
      cases h2' : a[i] with
      | none => rfl
      | some s' => simp [h2'] at h2
    rw [Array.getElem_toList (by
      have : a.toList.length = a.size := by simp
      omega)]
    exact h3
  simp [h1]

/-- A full cycle of the spread walk contains exactly
`ht` positions below `ht` (the walk permutes the residues). -/
theorem cycle_count {step ht n : Nat}
    (hcop : Nat.Coprime step (2 ^ n)) (hht : ht ≤ 2 ^ n) (t : Nat) :
    (List.range (2 ^ n)).countP
        (fun i => decide ((t + i * step) % 2 ^ n < ht)) = ht := by
  have hS : 0 < 2 ^ n := Nat.pow_pos (by decide)
  have hnodup : ((List.range (2 ^ n)).map
      (fun k => (t + k * step) % 2 ^ n)).Nodup :=
    orbit_nodup hcop
  have hcount : ((List.range (2 ^ n)).map
      (fun k => (t + k * step) % 2 ^ n)).countP
        (fun r => decide (r < ht)) = ht := by
    rw [List.countP_eq_length_filter]
    apply Nat.le_antisymm
    · have hsub : ((List.range (2 ^ n)).map
          (fun k => (t + k * step) % 2 ^ n)).filter
            (fun r => decide (r < ht)) ⊆ List.range ht := by
        intro x hx
        have hx2 := List.mem_filter.mp hx
        have : x < ht := by
          have h3 : decide (x < ht) = true := hx2.2
          exact of_decide_eq_true h3
        exact List.mem_range.mpr this
      have hnd : (((List.range (2 ^ n)).map
          (fun k => (t + k * step) % 2 ^ n)).filter
            (fun r => decide (r < ht))).Nodup :=
        List.filter_sublist.nodup hnodup
      have hle := hnd.length_le_of_subset hsub
      simpa using hle
    · have hsub : List.range ht ⊆ ((List.range (2 ^ n)).map
          (fun k => (t + k * step) % 2 ^ n)).filter
            (fun r => decide (r < ht)) := by
        intro y hy
        have hy1 : y < ht := List.mem_range.mp hy
        obtain ⟨k, hk, hEq⟩ := orbit_surj (start := t) hcop hS y
          (by omega)
        apply List.mem_filter.mpr
        refine ⟨?_, by simp [hy1]⟩
        rw [← hEq]
        exact List.mem_map.mpr ⟨k, List.mem_range.mpr hk, rfl⟩
      have hle := List.nodup_range.length_le_of_subset hsub
      simpa using hle
  have h2 : (List.range (2 ^ n)).countP
      (fun i => decide ((t + i * step) % 2 ^ n < ht)) =
      ((List.range (2 ^ n)).map
        (fun k => (t + k * step) % 2 ^ n)).countP
          (fun r => decide (r < ht)) := by
    rw [List.countP_map]
    apply List.countP_congr
    intro i _
    simp only [Function.comp_apply]
  rw [h2, hcount]

/-- The spread positions list (the step cycle filtered below
`ht`) has exactly `ht` entries: masking with `2 ^ n - 1` is
reduction mod `2 ^ n`, and the cycle permutes the residues, so
exactly the residues below `ht` survive the filter. -/
theorem spreadPositions_length {step ht n : Nat}
    (hcop : Nat.Coprime step (2 ^ n)) (hht : ht ≤ 2 ^ n) :
    (((List.range (2 ^ n)).map
        (fun k => (k * step) &&& (2 ^ n - 1))).filter
          (fun pos => pos < ht)).length = ht := by
  have hcount : ((List.range (2 ^ n)).map
        (fun k => (k * step) &&& (2 ^ n - 1))).countP
          (fun r => decide (r < ht)) = ht := by
    rw [List.countP_map]
    have hcongr : (List.range (2 ^ n)).countP
        ((fun r => decide (r < ht)) ∘
          (fun k => (k * step) &&& (2 ^ n - 1))) =
        (List.range (2 ^ n)).countP
          (fun i => decide ((0 + i * step) % 2 ^ n < ht)) := by
      apply List.countP_congr
      intro i _
      simp only [Function.comp_apply, Nat.zero_add,
        Nat.and_two_pow_sub_one_eq_mod]
    rw [hcongr]
    exact cycle_count hcop hht 0
  rw [← List.countP_eq_length_filter]
  exact hcount

/-- The spread positions are distinct: the step cycle permutes
the residues and filtering preserves distinctness. -/
theorem spreadPositions_nodup {step ht n : Nat}
    (hcop : Nat.Coprime step (2 ^ n)) :
    (((List.range (2 ^ n)).map
        (fun k => (k * step) &&& (2 ^ n - 1))).filter
          (fun pos => pos < ht)).Nodup := by
  have hmap : (List.range (2 ^ n)).map
        (fun k => (k * step) &&& (2 ^ n - 1)) =
      (List.range (2 ^ n)).map
        (fun k => (0 + k * step) % 2 ^ n) := by
    simp only [Nat.and_two_pow_sub_one_eq_mod, Nat.zero_add]
  rw [hmap]
  exact (orbit_nodup hcop).filter _

/-- Remaining positive probability over a `zipIdx`, plus the
`-1` count, is the total probability. -/
theorem remPos_add_countP_neg (xs : List (Int × Nat))
    (hmin : ∀ p ∈ xs, -1 ≤ p.fst) :
    (xs.map (fun p => if p.fst > 0 then p.fst.toNat else 0)).sum +
        xs.countP (fun p => p.fst == -1) =
      (xs.map (fun p => p.fst.natAbs)).sum := by
  induction xs with
  | nil => simp
  | cons p xs ih =>
    have htail := ih (fun q hq => hmin q (List.mem_cons_of_mem _ hq))
    have hp := hmin p (by simp)
    simp only [List.map_cons, List.sum_cons, List.countP_cons]
    by_cases h1 : p.fst = -1
    · have e1 : (if (-1 : Int) > 0 then (-1 : Int).toNat
          else 0) = 0 := rfl
      have e2 : (if ((-1 : Int) == -1) = true then (1 : Nat)
          else 0) = 1 := rfl
      have e3 : (-1 : Int).natAbs = 1 := rfl
      rw [h1, e1, e2, e3]
      omega
    · have hb : (p.fst == -1) = false := by
        cases h : (p.fst == -1) with
        | false => rfl
        | true =>
          have : p.fst = -1 := by simpa using h
          exact absurd this h1
      by_cases h2 : p.fst > 0
      · have hna : p.fst.natAbs = p.fst.toNat := by omega
        have e2 : (if (false = true) then (1 : Nat) else 0) =
            0 := rfl
        rw [ite_eq_left (by exact h2), hb, e2, hna]
        omega
      · have hp0 : p.fst = 0 := by omega
        have e1 : (if (0 : Int) > 0 then (0 : Int).toNat
            else 0) = 0 := rfl
        have e2 : (if ((0 : Int) == -1) = true then (1 : Nat)
            else 0) = 0 := rfl
        have e3 : (0 : Int).natAbs = 0 := rfl
        rw [hp0, e1, e2, e3]
        omega

theorem Fse.buildTable_ne (freqs : List Int) (accuracyLog : Nat) :
    Fse.buildTable freqs accuracyLog ≠ .error .impossible := by
  intro h
  simp only [Fse.buildTable] at h
  by_cases hacc : accuracyLog < Fse.minAccuracyLog
  · rw [ite_eq_left hacc] at h
    simp [throw_eq_error, Bind.bind, Except.bind] at h
  · rw [ite_eq_right hacc] at h
    have ha5 : 5 ≤ accuracyLog := by
      have h5 : Fse.minAccuracyLog = 5 := rfl
      omega
    by_cases hv1 : (Fse.probPoints freqs != 2 ^ accuracyLog) = true
    · simp [hv1, throw_eq_error, Bind.bind, Except.bind] at h
    · rw [ite_eq_right hv1] at h
      by_cases hv2 : List.countP (fun x => x != 0) freqs < 2
      · simp [hv2, throw_eq_error, Bind.bind, Except.bind] at h
      · rw [ite_eq_right hv2] at h
        by_cases hv3 : (freqs.any fun f => decide (f < -1) ||
            decide (f > ((2 ^ accuracyLog : Nat) : Int))) = true
        · rw [ite_eq_left hv3] at h
          simp [throw_eq_error, Bind.bind, Except.bind] at h
        · rw [ite_eq_right hv3] at h
          have hpoints : Fse.probPoints freqs = 2 ^ accuracyLog := by
            by_cases hh : Fse.probPoints freqs = 2 ^ accuracyLog
            · exact hh
            · exfalso
              apply hv1
              simp [hh]
          have hstepA : ∀ (x : Int × Nat) (as : List (Int × Nat))
              (st : Array (Option Nat) × Nat),
              ((x :: as).map (fun p => p.fst.natAbs)).sum <= st.snd ∧
                st.fst.size = 2 ^ accuracyLog ∧
                st.snd <= 2 ^ accuracyLog ∧
                (∀ p ∈ (x :: as), p.snd < freqs.length) ∧
                (∀ (i s : Nat), st.fst[i]? = some (some s) →
                  s < freqs.length) ∧
                (∀ i, st.snd ≤ i → i < 2 ^ accuracyLog →
                  ∃ s, st.fst[i]? = some (some s)) ∧
                (st.snd + ((freqs.zipIdx.countP
                    (fun p => p.fst == -1)) -
                  (x :: as).countP (fun p => p.fst == -1)) =
                  2 ^ accuracyLog ∧
                (x :: as).countP (fun p => p.fst == -1) ≤
                  freqs.zipIdx.countP (fun p => p.fst == -1)) →
              (fun x st => if (x.fst == -1) = true then
                st.fst.setOrImpossible (st.snd - 1) (some x.snd) >>= fun cells =>
                  pure (ForInStep.yield (cells, st.snd - 1))
              else pure (ForInStep.yield st)) x st ≠
                .error .impossible ∧
              (∀ b', (fun x st => if (x.fst == -1) = true then
                st.fst.setOrImpossible (st.snd - 1) (some x.snd) >>= fun cells =>
                  pure (ForInStep.yield (cells, st.snd - 1))
              else pure (ForInStep.yield st)) x st =
                .ok (.yield b') →
                (as.map (fun p => p.fst.natAbs)).sum <= b'.snd ∧
                  b'.fst.size = 2 ^ accuracyLog ∧
                  b'.snd <= 2 ^ accuracyLog ∧
                  (∀ p ∈ as, p.snd < freqs.length) ∧
                  (∀ (i s : Nat), b'.fst[i]? = some (some s) →
                    s < freqs.length) ∧
                  (∀ i, b'.snd ≤ i → i < 2 ^ accuracyLog →
                    ∃ s, b'.fst[i]? = some (some s)) ∧
                  (b'.snd + ((freqs.zipIdx.countP
                      (fun p => p.fst == -1)) -
                    as.countP (fun p => p.fst == -1)) =
                    2 ^ accuracyLog ∧
                  as.countP (fun p => p.fst == -1) ≤
                    freqs.zipIdx.countP (fun p => p.fst == -1))) ∧
              ∀ b', (fun x st => if (x.fst == -1) = true then
                st.fst.setOrImpossible (st.snd - 1) (some x.snd) >>= fun cells =>
                  pure (ForInStep.yield (cells, st.snd - 1))
              else pure (ForInStep.yield st)) x st =
                .ok (.done b') →
                (([] : List (Int × Nat)).map
                    (fun p => p.fst.natAbs)).sum <= b'.snd ∧
                  b'.fst.size = 2 ^ accuracyLog ∧
                  b'.snd <= 2 ^ accuracyLog ∧
                  (∀ p ∈ ([] : List (Int × Nat)),
                    p.snd < freqs.length) ∧
                  (∀ (i s : Nat), b'.fst[i]? = some (some s) →
                    s < freqs.length) ∧
                  (∀ i, b'.snd ≤ i → i < 2 ^ accuracyLog →
                    ∃ s, b'.fst[i]? = some (some s)) ∧
                  (b'.snd + ((freqs.zipIdx.countP
                      (fun p => p.fst == -1)) -
                    ([] : List (Int × Nat)).countP
                      (fun p => p.fst == -1)) =
                    2 ^ accuracyLog ∧
                  ([] : List (Int × Nat)).countP
                      (fun p => p.fst == -1) ≤
                    freqs.zipIdx.countP (fun p => p.fst == -1)) := by
            intro x as st hP
            obtain ⟨f, s⟩ := x
            obtain ⟨hsum, hsize, hthresh, hindices, hcontent, hhigh,
              hexact, hcountle⟩ := hP
            by_cases hf : (f == -1) = true
            · have hfeq : f = -1 := by simpa using hf
              have hindex : st.snd - 1 < st.fst.size := by
                have hhead : (((f, s) :: as).map
                    (fun p => p.fst.natAbs)).sum =
                    1 + (as.map (fun p => p.fst.natAbs)).sum := by
                  simp [hfeq]
                omega
              have hcnt : ((f, s) :: as).countP
                  (fun p => p.fst == -1) =
                  as.countP (fun p => p.fst == -1) + 1 := by
                simp [List.countP_cons, hf]
              refine ⟨?_, ?_, ?_⟩
              · simp only [hf]
                refine bind_ne_impossible
                  (setOrImpossible_ne_of_lt hindex) ?_
                intro cells
                exact pure_ne_impossible _
              · intro b' hb'
                simp only [hf] at hb'
                rcases bind_ok_cases hb' with ⟨cells, hset, hpure⟩
                cases hpure
                have hcellsize : cells.size = st.fst.size := by
                  unfold Array.setOrImpossible at hset
                  rw [dif_pos hindex] at hset
                  cases hset
                  rw [Array.size_set]
                have hsetEq : cells =
                    st.fst.set (st.snd - 1) (some s) hindex := by
                  unfold Array.setOrImpossible at hset
                  rw [dif_pos hindex] at hset
                  cases hset
                  rfl
                have hhead : (((f, s) :: as).map
                    (fun p => p.fst.natAbs)).sum =
                    1 + (as.map (fun p => p.fst.natAbs)).sum := by
                  simp [hfeq]
                refine ⟨by
                  show (as.map (fun p => p.fst.natAbs)).sum ≤
                    st.snd - 1
                  omega, hcellsize.trans hsize, by
                  show st.snd - 1 ≤ 2 ^ accuracyLog
                  omega, ?_, ?_, ?_, ?_, by omega⟩
                · intro p hp
                  exact hindices p (List.mem_cons_of_mem _ hp)
                · intro i s' hi
                  rw [hsetEq, Array.getElem?_set] at hi
                  by_cases hii : st.snd - 1 = i
                  · subst hii
                    rw [if_pos rfl] at hi
                    cases hi
                    exact hindices (f, s) (by simp)
                  · rw [if_neg hii] at hi
                    exact hcontent i s' hi
                · intro i hi1 hi2
                  by_cases hii : st.snd - 1 = i
                  · subst hii
                    refine ⟨s, ?_⟩
                    rw [hsetEq, Array.getElem?_set, if_pos rfl]
                  · have hi3 : st.snd ≤ i := by omega
                    obtain ⟨s', hs'⟩ := hhigh i hi3 hi2
                    refine ⟨s', ?_⟩
                    rw [hsetEq, Array.getElem?_set, if_neg hii]
                    exact hs'
                · omega
              · intro b' hb'
                simp only [hf] at hb'
                rcases bind_ok_cases hb' with ⟨cells, hset, hpure⟩
                cases hpure
            · have hf2 : (f == -1) = false := by
                cases h2 : (f == -1) with
                | false => rfl
                | true => exact absurd h2 hf
              have hcnt : ((f, s) :: as).countP
                  (fun p => p.fst == -1) =
                  as.countP (fun p => p.fst == -1) := by
                simp [List.countP_cons, hf2]
              refine ⟨?_, ?_, ?_⟩
              · simp only [hf]
                exact pure_ne_impossible _
              · intro b' hb'
                simp only [hf] at hb'
                cases hb'
                have hhead : (as.map (fun p => p.fst.natAbs)).sum <=
                    (((f, s) :: as).map (fun p => p.fst.natAbs)).sum := by
                  simp
                refine ⟨by omega, hsize, hthresh, ?_, hcontent, hhigh,
                  by omega, by omega⟩
                intro p hp
                exact hindices p (List.mem_cons_of_mem _ hp)
              · intro b' hb'
                simp only [hf] at hb'
                cases hb'

          have hinitA :
              (freqs.zipIdx.map (fun p => p.fst.natAbs)).sum <=
                2 ^ accuracyLog ∧
              (Array.replicate (2 ^ accuracyLog) (none : Option Nat)).size =
                2 ^ accuracyLog ∧
              2 ^ accuracyLog <= 2 ^ accuracyLog ∧
              (∀ p ∈ freqs.zipIdx, p.snd < freqs.length) ∧
              (∀ (i s : Nat), (Array.replicate (2 ^ accuracyLog)
                  (none : Option Nat))[i]? = some (some s) →
                s < freqs.length) ∧
              (∀ i, 2 ^ accuracyLog ≤ i → i < 2 ^ accuracyLog →
                ∃ s, (Array.replicate (2 ^ accuracyLog)
                  (none : Option Nat))[i]? = some (some s)) ∧
              (2 ^ accuracyLog + ((freqs.zipIdx.countP
                  (fun p => p.fst == -1)) -
                freqs.zipIdx.countP (fun p => p.fst == -1)) =
                2 ^ accuracyLog) ∧
              freqs.zipIdx.countP (fun p => p.fst == -1) ≤
                freqs.zipIdx.countP (fun p => p.fst == -1) := by
            refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
            · have heq : (freqs.zipIdx.map (fun p => p.fst.natAbs)).sum =
                  2 ^ accuracyLog := by
                rw [zipIdx_points_sum, ← Fse.probPoints_eq_sum, hpoints]
              omega
            · simp
            · exact Nat.le_refl _
            · exact zipIdx_snd_lt freqs
            · intro i s hi
              simp [Array.getElem?_replicate] at hi
            · intro i hi1 hi2
              exfalso
              omega
            · simp
            · exact Nat.le_refl _
          rcases bind_error_impossible_cases h with hsub | ⟨stA, hsub, h⟩
          · exact (forIn_preserves_ne (xs := freqs.zipIdx)
              (init := (Array.replicate (2 ^ accuracyLog)
                (none : Option Nat), 2 ^ accuracyLog))
              (P := fun xs st => (xs.map (fun p => p.fst.natAbs)).sum <= st.snd ∧ st.fst.size = 2 ^ accuracyLog ∧ st.snd <= 2 ^ accuracyLog ∧ (∀ p ∈ xs, p.snd < freqs.length) ∧ (∀ (i s : Nat), st.fst[i]? = some (some s) → s < freqs.length) ∧ (∀ i, st.snd ≤ i → i < 2 ^ accuracyLog → ∃ s, st.fst[i]? = some (some s)) ∧ (st.snd + ((freqs.zipIdx.countP (fun p => p.fst == -1)) - xs.countP (fun p => p.fst == -1)) = 2 ^ accuracyLog ∧ xs.countP (fun p => p.fst == -1) ≤ freqs.zipIdx.countP (fun p => p.fst == -1))) hstepA hinitA).1 hsub
          · have hA := (forIn_preserves_ne (xs := freqs.zipIdx)
              (init := (Array.replicate (2 ^ accuracyLog)
                (none : Option Nat), 2 ^ accuracyLog))
              (P := fun xs st => (xs.map (fun p => p.fst.natAbs)).sum <= st.snd ∧ st.fst.size = 2 ^ accuracyLog ∧ st.snd <= 2 ^ accuracyLog ∧ (∀ p ∈ xs, p.snd < freqs.length) ∧ (∀ (i s : Nat), st.fst[i]? = some (some s) → s < freqs.length) ∧ (∀ i, st.snd ≤ i → i < 2 ^ accuracyLog → ∃ s, st.fst[i]? = some (some s)) ∧ (st.snd + ((freqs.zipIdx.countP (fun p => p.fst == -1)) - xs.countP (fun p => p.fst == -1)) = 2 ^ accuracyLog ∧ xs.countP (fun p => p.fst == -1) ≤ freqs.zipIdx.countP (fun p => p.fst == -1))) hstepA hinitA).2 stA hsub
            have hminFreq : ∀ f ∈ freqs, -1 ≤ f := by
              intro f hfmem
              by_cases hlt : f < -1
              · exfalso
                apply hv3
                rw [List.any_eq_true]
                exact ⟨f, hfmem, by simp [hlt]⟩
              · omega
            have hsumZip : (freqs.zipIdx.map
                  (fun p => p.fst.natAbs)).sum = 2 ^ accuracyLog := by
              rw [zipIdx_points_sum, ← Fse.probPoints_eq_sum, hpoints]
            have hstepA2 : ∀ (x : Int × Nat) (as : List (Int × Nat))
                (st : Array (Option Nat) × Nat),
                ((x :: as).map (fun p => p.fst.natAbs)).sum ≤ st.snd ∧
                  (∀ i, i < st.snd → st.fst[i]? = some none) ∧
                  (st.fst.toList.countP Option.isSome +
                      (x :: as).countP (fun p => p.fst == -1) =
                    freqs.zipIdx.countP (fun p => p.fst == -1)) ∧
                  st.fst.size = 2 ^ accuracyLog ∧
                  st.snd ≤ 2 ^ accuracyLog →
                (fun x st => if (x.fst == -1) = true then
                  st.fst.setOrImpossible (st.snd - 1) (some x.snd) >>= fun cells =>
                    pure (ForInStep.yield (cells, st.snd - 1))
                else pure (ForInStep.yield st)) x st ≠
                  .error .impossible ∧
                (∀ b', (fun x st => if (x.fst == -1) = true then
                  st.fst.setOrImpossible (st.snd - 1) (some x.snd) >>= fun cells =>
                    pure (ForInStep.yield (cells, st.snd - 1))
                else pure (ForInStep.yield st)) x st =
                  .ok (.yield b') →
                  (as.map (fun p => p.fst.natAbs)).sum ≤ b'.snd ∧
                    (∀ i, i < b'.snd → b'.fst[i]? = some none) ∧
                    (b'.fst.toList.countP Option.isSome +
                        as.countP (fun p => p.fst == -1) =
                      freqs.zipIdx.countP (fun p => p.fst == -1)) ∧
                    b'.fst.size = 2 ^ accuracyLog ∧
                    b'.snd ≤ 2 ^ accuracyLog) ∧
                ∀ b', (fun x st => if (x.fst == -1) = true then
                  st.fst.setOrImpossible (st.snd - 1) (some x.snd) >>= fun cells =>
                    pure (ForInStep.yield (cells, st.snd - 1))
                else pure (ForInStep.yield st)) x st =
                  .ok (.done b') →
                  (([] : List (Int × Nat)).map
                      (fun p => p.fst.natAbs)).sum ≤ b'.snd ∧
                    (∀ i, i < b'.snd → b'.fst[i]? = some none) ∧
                    (b'.fst.toList.countP Option.isSome +
                        ([] : List (Int × Nat)).countP
                          (fun p => p.fst == -1) =
                      freqs.zipIdx.countP (fun p => p.fst == -1)) ∧
                    b'.fst.size = 2 ^ accuracyLog ∧
                    b'.snd ≤ 2 ^ accuracyLog := by
              intro x as st hP
              obtain ⟨f, s⟩ := x
              obtain ⟨hsum2, hbelow, hfilled, hsize2, hle2⟩ := hP
              by_cases hf : (f == -1) = true
              · have hfeq : f = -1 := by simpa using hf
                have hhead : (((f, s) :: as).map
                      (fun p => p.fst.natAbs)).sum =
                    1 + (as.map (fun p => p.fst.natAbs)).sum := by
                  simp [hfeq]
                have hge1 : 1 ≤ st.snd := by omega
                have hindex : st.snd - 1 < st.fst.size := by omega
                have hcnt : ((f, s) :: as).countP
                    (fun p => p.fst == -1) =
                    as.countP (fun p => p.fst == -1) + 1 := by
                  simp [List.countP_cons, hf]
                refine ⟨?_, ?_, ?_⟩
                · simp only [hf]
                  refine bind_ne_impossible
                    (setOrImpossible_ne_of_lt hindex) ?_
                  intro cells
                  exact pure_ne_impossible _
                · intro b' hb'
                  simp only [hf] at hb'
                  rcases bind_ok_cases hb' with ⟨cells, hset, hpure⟩
                  cases hpure
                  have hsetEq : cells =
                      st.fst.set (st.snd - 1) (some s) hindex := by
                    unfold Array.setOrImpossible at hset
                    rw [dif_pos hindex] at hset
                    cases hset
                    rfl
                  have hcell : st.fst[st.snd - 1]? = some none :=
                    hbelow (st.snd - 1) (by omega)
                  refine ⟨by omega, ?_, ?_, ?_, by omega⟩
                  · intro i hi
                    rw [hsetEq, Array.getElem?_set]
                    by_cases hii : st.snd - 1 = i
                    · omega
                    · rw [if_neg hii]
                      exact hbelow i (by omega)
                  · rw [hsetEq, countP_isSome_set hindex s hcell]
                    omega
                  · rw [hsetEq, Array.size_set]
                    exact hsize2
                · intro b' hb'
                  simp only [hf] at hb'
                  rcases bind_ok_cases hb' with ⟨cells, hset, hpure⟩
                  cases hpure
              · have hf2 : (f == -1) = false := by
                  cases h2 : (f == -1) with
                  | false => rfl
                  | true => exact absurd h2 hf
                have hcnt : ((f, s) :: as).countP
                    (fun p => p.fst == -1) =
                    as.countP (fun p => p.fst == -1) := by
                  simp [List.countP_cons, hf2]
                refine ⟨?_, ?_, ?_⟩
                · simp only [hf]
                  exact pure_ne_impossible _
                · intro b' hb'
                  simp only [hf] at hb'
                  cases hb'
                  have hhead : (as.map (fun p => p.fst.natAbs)).sum <=
                      (((f, s) :: as).map
                        (fun p => p.fst.natAbs)).sum := by
                    simp
                  exact ⟨by omega, hbelow, by omega, hsize2, hle2⟩
                · intro b' hb'
                  simp only [hf] at hb'
                  cases hb'
            have hinitA2 :
                (freqs.zipIdx.map (fun p => p.fst.natAbs)).sum ≤
                  2 ^ accuracyLog ∧
                (∀ i, i < 2 ^ accuracyLog →
                  (Array.replicate (2 ^ accuracyLog)
                    (none : Option Nat))[i]? = some none) ∧
                ((Array.replicate (2 ^ accuracyLog)
                      (none : Option Nat)).toList.countP
                    Option.isSome +
                  freqs.zipIdx.countP (fun p => p.fst == -1) =
                  freqs.zipIdx.countP (fun p => p.fst == -1)) ∧
                (Array.replicate (2 ^ accuracyLog)
                  (none : Option Nat)).size = 2 ^ accuracyLog ∧
                2 ^ accuracyLog ≤ 2 ^ accuracyLog := by
              refine ⟨by omega, ?_, ?_, by simp, Nat.le_refl _⟩
              · intro i hi
                simp [Array.getElem?_replicate, hi]
              · simp [Array.toList_replicate, List.countP_replicate]
            have hA2 := (forIn_preserves_ne (xs := freqs.zipIdx)
              (init := (Array.replicate (2 ^ accuracyLog)
                (none : Option Nat), 2 ^ accuracyLog))
              (P := fun xs st =>
                (xs.map (fun p => p.fst.natAbs)).sum ≤ st.snd ∧
                  (∀ i, i < st.snd → st.fst[i]? = some none) ∧
                  (st.fst.toList.countP Option.isSome +
                      xs.countP (fun p => p.fst == -1) =
                    freqs.zipIdx.countP (fun p => p.fst == -1)) ∧
                  st.fst.size = 2 ^ accuracyLog ∧
                  st.snd ≤ 2 ^ accuracyLog)
              hstepA2 hinitA2).2 stA hsub
            obtain ⟨hAsize, hAle, hAcontent, hAtail, hAcount⟩ :
                stA.fst.size = 2 ^ accuracyLog ∧
                  stA.snd ≤ 2 ^ accuracyLog ∧
                  (∀ (i s : Nat), stA.fst[i]? = some (some s) →
                    s < freqs.length) ∧
                  (∀ i, stA.snd ≤ i → i < 2 ^ accuracyLog →
                    ∃ s, stA.fst[i]? = some (some s)) ∧
                  stA.snd + (freqs.zipIdx.countP
                      (fun p => p.fst == -1) -
                    ([] : List (Int × Nat)).countP
                      (fun p => p.fst == -1)) =
                    2 ^ accuracyLog := by
              obtain ⟨-, hs2, hl2, -, hc2, ht2, ⟨hct2, -⟩⟩ := hA
              exact ⟨hs2, hl2, hc2, ht2, hct2⟩
            obtain ⟨hbelowA, hfilledA⟩ :
                (∀ i, i < stA.snd → stA.fst[i]? = some none) ∧
                  stA.fst.toList.countP Option.isSome =
                    freqs.zipIdx.countP (fun p => p.fst == -1) := by
              obtain ⟨-, hb2, hf2, -, -⟩ := hA2
              exact ⟨hb2, by simpa using hf2⟩
            have key : ∀ (a b : Nat),
                (a % 2 ^ accuracyLog + b) % 2 ^ accuracyLog =
                  (a + b) % 2 ^ accuracyLog := by
              intro a b
              rw [Nat.add_mod, Nat.mod_mod, ← Nat.add_mod]
            have hcop : Nat.Coprime
                (2 ^ accuracyLog / 2 + 2 ^ accuracyLog / 8 + 3)
                (2 ^ accuracyLog) := step_coprime_two_pow ha5
            have hSpos : 0 < 2 ^ accuracyLog :=
              Nat.pow_pos (by decide)
            have hinitB :
                stA.fst.size = 2 ^ accuracyLog ∧
                (((List.range (2 ^ accuracyLog)).map
                    (fun k => (k * (2 ^ accuracyLog / 2 +
                        2 ^ accuracyLog / 8 + 3)) &&&
                      (2 ^ accuracyLog - 1))).filter
                      (fun pos => pos < stA.snd)).Nodup ∧
                (∀ y ∈ (((List.range (2 ^ accuracyLog)).map
                    (fun k => (k * (2 ^ accuracyLog / 2 +
                        2 ^ accuracyLog / 8 + 3)) &&&
                      (2 ^ accuracyLog - 1))).filter
                      (fun pos => pos < stA.snd)), y < stA.snd) ∧
                (∀ y ∈ (((List.range (2 ^ accuracyLog)).map
                    (fun k => (k * (2 ^ accuracyLog / 2 +
                        2 ^ accuracyLog / 8 + 3)) &&&
                      (2 ^ accuracyLog - 1))).filter
                      (fun pos => pos < stA.snd)),
                  stA.fst[y]? = some none) ∧
                (∀ p ∈ freqs.zipIdx, p ∈ freqs.zipIdx) ∧
                (∀ (i s : Nat), stA.fst[i]? = some (some s) →
                  s < freqs.length) ∧
                (∀ i, stA.snd ≤ i → i < 2 ^ accuracyLog →
                  ∃ s, stA.fst[i]? = some (some s)) ∧
                stA.fst.toList.countP Option.isSome +
                    (((List.range (2 ^ accuracyLog)).map
                      (fun k => (k * (2 ^ accuracyLog / 2 +
                          2 ^ accuracyLog / 8 + 3)) &&&
                        (2 ^ accuracyLog - 1))).filter
                        (fun pos => pos < stA.snd)).length =
                  2 ^ accuracyLog ∧
                (((List.range (2 ^ accuracyLog)).map
                    (fun k => (k * (2 ^ accuracyLog / 2 +
                        2 ^ accuracyLog / 8 + 3)) &&&
                      (2 ^ accuracyLog - 1))).filter
                      (fun pos => pos < stA.snd)).length =
                  (freqs.zipIdx.map
                    (fun p => if p.fst > 0 then p.fst.toNat
                      else 0)).sum := by
              have hlenPos : (((List.range (2 ^ accuracyLog)).map
                    (fun k => (k * (2 ^ accuracyLog / 2 +
                        2 ^ accuracyLog / 8 + 3)) &&&
                      (2 ^ accuracyLog - 1))).filter
                      (fun pos => pos < stA.snd)).length =
                  stA.snd :=
                spreadPositions_length hcop hAle
              have hAcount' : stA.snd + freqs.zipIdx.countP
                    (fun p => p.fst == -1) = 2 ^ accuracyLog := by
                simpa using hAcount
              have hrem := remPos_add_countP_neg freqs.zipIdx
                (fun p hp => hminFreq p.fst
                  (zipIdx_fst_mem freqs p hp))
              refine ⟨hAsize, spreadPositions_nodup hcop, ?_, ?_,
                fun p hp => hp, hAcontent, hAtail, by omega,
                by omega⟩
              · intro y hy
                exact of_decide_eq_true (List.mem_filter.mp hy).2
              · intro y hy
                exact hbelowA y
                  (of_decide_eq_true (List.mem_filter.mp hy).2)
            have hloopB := forIn_preserves_ne
              (xs := freqs.zipIdx)
              (init := (stA.fst,
                ((List.range (2 ^ accuracyLog)).map
                    (fun k => (k * (2 ^ accuracyLog / 2 +
                        2 ^ accuracyLog / 8 + 3)) &&&
                      (2 ^ accuracyLog - 1))).filter
                      (fun pos => pos < stA.snd)))
              (P := fun xs st =>
                st.fst.size = 2 ^ accuracyLog ∧
                st.snd.Nodup ∧
                (∀ y ∈ st.snd, y < stA.snd) ∧
                (∀ y ∈ st.snd, st.fst[y]? = some none) ∧
                (∀ p ∈ xs, p ∈ freqs.zipIdx) ∧
                (∀ (i s : Nat), st.fst[i]? = some (some s) →
                  s < freqs.length) ∧
                (∀ i, stA.snd ≤ i → i < 2 ^ accuracyLog →
                  ∃ s, st.fst[i]? = some (some s)) ∧
                st.fst.toList.countP Option.isSome +
                    st.snd.length =
                  2 ^ accuracyLog ∧
                st.snd.length = (xs.map
                    (fun p => if p.fst > 0 then p.fst.toNat
                      else 0)).sum)
              (step := fun (x : Int × Nat)
                  (st : Array (Option Nat) × List Nat) =>
                if x.fst > 0 then do
                  let s ← forIn (List.range x.fst.toNat)
                    (st.fst, st.snd)
                    (fun (_ : Nat)
                        (st2 : Array (Option Nat) × List Nat) =>
                      match st2.snd with
                      | [] => do
                        throw DecodeError.impossible
                        pure (ForInStep.yield (st2.fst, st2.snd))
                      | pos :: rest => do
                        let cells ← st2.fst.setOrImpossible pos
                          (some x.snd)
                        pure (ForInStep.yield (cells, rest)))
                  pure (ForInStep.yield (s.fst, s.snd))
                else pure (ForInStep.yield (st.fst, st.snd)))
              (by
                intro x as st hP
                obtain ⟨hsize, hnodup, hlt, hempty, hmem, hcontent,
                  htail, hcount, hlenEq⟩ := hP
                by_cases hf : x.fst > 0
                · have hxmem : x ∈ freqs.zipIdx :=
                    hmem x (by simp)
                  have hxsnd : x.snd < freqs.length :=
                    zipIdx_snd_lt freqs x hxmem
                  have hinitIn :
                      st.fst.size = 2 ^ accuracyLog ∧
                      st.snd.Nodup ∧
                      (∀ y ∈ st.snd, y < stA.snd) ∧
                      (∀ y ∈ st.snd, st.fst[y]? = some none) ∧
                      (∀ (i s : Nat), st.fst[i]? = some (some s) →
                        s < freqs.length) ∧
                      (∀ i, stA.snd ≤ i → i < 2 ^ accuracyLog →
                        ∃ s, st.fst[i]? = some (some s)) ∧
                      st.fst.toList.countP Option.isSome +
                          st.snd.length =
                        2 ^ accuracyLog ∧
                      st.snd.length =
                        (List.range x.fst.toNat).length +
                          (as.map (fun p => if p.fst > 0
                            then p.fst.toNat else 0)).sum := by
                    refine ⟨hsize, hnodup, hlt, hempty, hcontent,
                      htail, hcount, ?_⟩
                    rw [List.length_range]
                    have hsum : ((x :: as).map
                          (fun p => if p.fst > 0
                            then p.fst.toNat else 0)).sum =
                        x.fst.toNat + (as.map
                          (fun p => if p.fst > 0
                            then p.fst.toNat else 0)).sum := by
                      simp [hf]
                    omega
                  have hinner := forIn_preserves_ne
                    (xs := List.range x.fst.toNat)
                    (init := (st.fst, st.snd))
                    (P := fun l st2 =>
                      st2.fst.size = 2 ^ accuracyLog ∧
                      st2.snd.Nodup ∧
                      (∀ y ∈ st2.snd, y < stA.snd) ∧
                      (∀ y ∈ st2.snd, st2.fst[y]? = some none) ∧
                      (∀ (i s : Nat), st2.fst[i]? =
                          some (some s) →
                        s < freqs.length) ∧
                      (∀ i, stA.snd ≤ i → i < 2 ^ accuracyLog →
                        ∃ s, st2.fst[i]? = some (some s)) ∧
                      st2.fst.toList.countP Option.isSome +
                          st2.snd.length =
                        2 ^ accuracyLog ∧
                      st2.snd.length = l.length + (as.map
                          (fun p => if p.fst > 0
                            then p.fst.toNat else 0)).sum)
                    (step := fun (_ : Nat)
                        (st2 : Array (Option Nat) × List Nat) =>
                      match st2.snd with
                      | [] => do
                        throw DecodeError.impossible
                        pure (ForInStep.yield (st2.fst, st2.snd))
                      | pos :: rest => do
                        let cells ← st2.fst.setOrImpossible pos
                          (some x.snd)
                        pure (ForInStep.yield (cells, rest)))
                    (by
                      intro a asIn st2 hQ
                      obtain ⟨hsize2, hnodup2, hlt2, hempty2,
                        hcontent2, htail2, hcount2, hlen2⟩ := hQ
                      obtain ⟨pos, rest, hsc⟩ :
                          ∃ pos rest, st2.snd = pos :: rest := by
                        cases h0 : st2.snd with
                        | nil =>
                          exfalso
                          simp only [h0, List.length_nil,
                            List.length_cons] at hlen2
                          omega
                        | cons p r => exact ⟨p, r, rfl⟩
                      have hposmem : pos ∈ st2.snd := by
                        rw [hsc]; simp
                      have hposlt : pos < stA.snd := hlt2 pos hposmem
                      have hpossize : pos < st2.fst.size := by
                        rw [hsize2]; omega
                      have hcell : st2.fst[pos]? = some none :=
                        hempty2 pos hposmem
                      have hnd : (pos :: rest).Nodup := by
                        rw [← hsc]; exact hnodup2
                      have hnotin : pos ∉ rest :=
                        (List.nodup_cons.mp hnd).1
                      have hlenSc : st2.snd.length =
                          rest.length + 1 := by
                        rw [hsc]; simp
                      refine ⟨?_, ?_, ?_⟩
                      · rw [hsc]
                        exact bind_ne_impossible
                          (setOrImpossible_ne_of_lt hpossize)
                          (fun _ => pure_ne_impossible _)
                      · intro b' hb'
                        rw [hsc] at hb'
                        rcases bind_ok_cases hb' with
                          ⟨cells, hset, hpure⟩
                        cases hpure
                        have hsetEq : cells =
                            st2.fst.set pos (some x.snd)
                              hpossize := by
                          unfold Array.setOrImpossible at hset
                          rw [dif_pos hpossize] at hset
                          cases hset
                          rfl
                        refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
                        · rw [hsetEq, Array.size_set]
                          exact hsize2
                        · exact (List.nodup_cons.mp hnd).2
                        · intro y hy
                          exact hlt2 y (by
                            rw [hsc]
                            exact List.mem_cons_of_mem pos hy)
                        · intro y hy
                          rw [hsetEq, Array.getElem?_set]
                          rw [if_neg (by
                            intro h; subst h; exact hnotin hy)]
                          exact hempty2 y (by
                            rw [hsc]
                            exact List.mem_cons_of_mem pos hy)
                        · intro i s hi
                          by_cases hpi : pos = i
                          · rw [hsetEq, Array.getElem?_set,
                              if_pos hpi] at hi
                            cases hi
                            exact hxsnd
                          · rw [hsetEq, Array.getElem?_set,
                              if_neg hpi] at hi
                            exact hcontent2 i s hi
                        · intro i hi1 hi2
                          obtain ⟨s, hs⟩ := htail2 i hi1 hi2
                          refine ⟨s, ?_⟩
                          rw [hsetEq, Array.getElem?_set,
                            if_neg (by omega : pos ≠ i)]
                          exact hs
                        · dsimp only
                          rw [hsetEq,
                            countP_isSome_set hpossize x.snd hcell]
                          omega
                        · dsimp only
                          have hlenCons : (a :: asIn).length =
                              asIn.length + 1 := List.length_cons
                          omega
                      · intro b' hb'
                        rw [hsc] at hb'
                        rcases bind_ok_cases hb' with
                          ⟨cells, hset, hrest⟩
                        cases hrest)
                    hinitIn
                  refine ⟨?_, ?_, ?_⟩
                  · simp only [hf]
                    exact bind_ne_impossible hinner.1
                      (fun _ => pure_ne_impossible _)
                  · intro b' hb'
                    simp only [hf] at hb'
                    rcases bind_ok_cases hb' with
                      ⟨st2, hinnerEq, hpure⟩
                    cases hpure
                    obtain ⟨hsize2, hnodup2, hlt2, hempty2,
                      hcontent2, htail2, hcount2, hlen2⟩ :=
                      hinner.2 st2 hinnerEq
                    refine ⟨hsize2, hnodup2, hlt2, hempty2, ?_,
                      hcontent2, htail2, hcount2, by
                      simpa using hlen2⟩
                    intro p hp
                    exact hmem p (List.mem_cons_of_mem _ hp)
                  · intro b' hb'
                    simp only [hf] at hb'
                    rcases bind_ok_cases hb' with
                      ⟨st2, hinnerEq, hpure⟩
                    cases hpure
                · refine ⟨?_, ?_, ?_⟩
                  · simp only [hf]
                    exact pure_ne_impossible _
                  · intro b' hb'
                    simp only [hf] at hb'
                    cases hb'
                    refine ⟨hsize, hnodup, hlt, hempty, ?_,
                      hcontent, htail, hcount, ?_⟩
                    · intro p hp
                      exact hmem p (List.mem_cons_of_mem _ hp)
                    · have hrem : ((x :: as).map
                            (fun p => if p.fst > 0
                              then p.fst.toNat else 0)).sum =
                          (as.map (fun p => if p.fst > 0
                              then p.fst.toNat else 0)).sum := by
                        simp [hf]
                      dsimp only at hlenEq ⊢
                      omega
                  · intro b' hb'
                    simp only [hf] at hb'
                    cases hb')
              hinitB
            rcases bind_error_impossible_cases h with
              hsub | ⟨stB, hsub, h⟩
            · exact hloopB.1 hsub
            · have hB := hloopB.2 stB hsub
              obtain ⟨hBsize, -, -, -, -, hBcontent, -, hBcount,
                hBlen⟩ := hB
              have hBfilled :
                  stB.fst.toList.countP Option.isSome =
                    2 ^ accuracyLog := by
                have hlen0 : stB.snd.length = 0 := by
                  simpa using hBlen
                omega
              by_cases hpos : (!stB.snd.isEmpty) = true
              · exfalso
                have hlen0 : stB.snd.length = 0 := by
                  simpa using hBlen
                have hnil : stB.snd = [] :=
                  List.eq_nil_of_length_eq_zero hlen0
                rw [hnil] at hpos
                simp at hpos
              · rw [ite_eq_right hpos] at h
                have hinitC :
                    ((freqs.map
                        (fun f => if (f == -1) = true then 1
                          else f.toNat)).toArray,
                      ([] : List Fse.Entry)).fst.size =
                      freqs.length ∧
                    ∀ i ∈ List.range (2 ^ accuracyLog),
                      i < 2 ^ accuracyLog := by
                  refine ⟨by simp [List.size_toArray], ?_⟩
                  intro i hi
                  exact List.mem_range.mp hi
                have hloopC := forIn_preserves_ne
                  (xs := List.range (2 ^ accuracyLog))
                  (init := ((freqs.map
                      (fun f => if (f == -1) = true then 1
                        else f.toNat)).toArray,
                    ([] : List Fse.Entry)))
                  (P := fun l st =>
                    st.fst.size = freqs.length ∧
                    ∀ i ∈ l, i < 2 ^ accuracyLog)
                  (step := fun (i : Nat)
                      (st : Array Nat × List Fse.Entry) =>
                    match stB.fst[i]? with
                    | some (some sym) =>
                      match st.fst[sym]? with
                      | some next =>
                        st.fst.setOrImpossible sym (next + 1) >>=
                          fun counters =>
                          pure (ForInStep.yield (counters,
                            { symbol := sym,
                              numBits := accuracyLog -
                                Fse.highestBit next,
                              baseline := (next <<<
                                  (accuracyLog -
                                    Fse.highestBit next)) -
                                2 ^ accuracyLog } :: st.snd))
                      | none => throw .impossible
                    | _ => throw .impossible)
                  (by
                    intro i asC st hP
                    obtain ⟨hctrSize, hbound⟩ := hP
                    have hi : i < 2 ^ accuracyLog :=
                      hbound i (by simp)
                    have hfilli := filled_of_countP_eq
                      (a := stB.fst)
                      (by rw [hBfilled]; exact hBsize.symm)
                      (by rw [hBsize]; exact hi)
                    cases hcell : stB.fst[i]? with
                    | none =>
                      refine ⟨?_, ?_, ?_⟩ <;>
                        (exfalso
                         obtain ⟨s, hs⟩ := hfilli
                         rw [hcell] at hs
                         cases hs)
                    | some cell =>
                      cases cell with
                      | none =>
                        refine ⟨?_, ?_, ?_⟩ <;>
                          (exfalso
                           obtain ⟨s, hs⟩ := hfilli
                           rw [hcell] at hs
                           cases hs)
                      | some sym =>
                        cases hctr : st.fst[sym]? with
                        | none =>
                          refine ⟨?_, ?_, ?_⟩ <;>
                            (exfalso
                             have hsym : sym < freqs.length :=
                               hBcontent i sym hcell
                             have hnone :=
                               Array.getElem?_eq_none_iff.mp hctr
                             omega)
                        | some next =>
                          have hsymlt : sym < st.fst.size :=
                            (Array.getElem?_eq_some_iff.mp
                              hctr).1
                          refine ⟨?_, ?_, ?_⟩
                          · simp only [hcell, hctr]
                            exact bind_ne_impossible
                              (setOrImpossible_ne_of_lt hsymlt)
                              (fun _ => pure_ne_impossible _)
                          · intro b' hb'
                            simp only [hcell, hctr] at hb'
                            rcases bind_ok_cases hb' with
                              ⟨counters, hset, hpure⟩
                            cases hpure
                            refine ⟨?_, ?_⟩
                            · have hsetEq : counters =
                                  st.fst.set sym (next + 1)
                                    hsymlt := by
                                unfold Array.setOrImpossible
                                  at hset
                                rw [dif_pos hsymlt] at hset
                                cases hset
                                rfl
                              rw [hsetEq, Array.size_set]
                              exact hctrSize
                            · intro i' hi'
                              exact hbound i'
                                (List.mem_cons_of_mem _ hi')
                          · intro b' hb'
                            simp only [hcell, hctr] at hb'
                            rcases bind_ok_cases hb' with
                              ⟨counters, hset, hpure⟩
                            cases hpure)
                  hinitC
                rcases bind_error_impossible_cases h with
                  hsub | ⟨stC, hsub, h⟩
                · exact hloopC.1 hsub
                · cases h
/-- A member's absolute value is at most the sum of absolute
values. -/
theorem natAbs_le_sum (f : Int) (l : List Int) (hf : f ∈ l) :
    f.natAbs ≤ (l.map Int.natAbs).sum := by
  induction l with
  | nil => cases hf
  | cons a l ih =>
    simp only [List.map_cons, List.sum_cons]
    rcases List.mem_cons.mp hf with rfl | hf
    · omega
    · have hih := ih hf
      omega

/-- Membership in a `zipIdx` pins down the list element. -/
theorem zipIdx_fst_getElem? (l : List Int) (f : Int) (s : Nat)
    (h : (f, s) ∈ l.zipIdx) : l[s]? = some f := by
  have aux : ∀ (l : List Int) (start : Nat) (p : Int × Nat),
      p ∈ l.zipIdx start → start ≤ p.snd ∧
        l[p.snd - start]? = some p.fst := by
    intro l
    induction l with
    | nil => intro start p hp; cases hp
    | cons f fs ih =>
      intro start p hp
      have h1 : (f :: fs).zipIdx start =
          (f, start) :: fs.zipIdx (start + 1) := by
        simp [List.zipIdx]
      rw [h1] at hp
      rcases List.mem_cons.mp hp with rfl | hp2
      · simp
      · obtain ⟨hge, h2⟩ := ih (start + 1) p hp2
        refine ⟨by omega, ?_⟩
        have hsucc : p.snd - start = (p.snd - (start + 1)) + 1 := by
          omega
        rw [hsucc, List.getElem?_cons_succ]
        exact h2
  exact (aux l 0 (f, s) h).2

/-- Facts about a table built by `buildTable`: it is a full
`2 ^ accuracyLog` table whose entries carry present symbols
(a symbol with a non-zero frequency, at its own index), read at
most `accuracyLog` bits, and produce in-range next states. The
loop invariants are the ones from `Fse.buildTable_ne`, rerun for
the success equations. -/
theorem Fse.buildTable_ok (freqs : List Int) (accuracyLog : Nat)
    (table : Fse.Table)
    (hok : Fse.buildTable freqs accuracyLog = .ok table) :
    ∃ entries, table = .normal accuracyLog entries ∧
      entries.size = 2 ^ accuracyLog ∧
      ∀ i (hi : i < entries.size),
        entries[i].symbol < freqs.length ∧
        (∃ f, (f, entries[i].symbol) ∈ freqs.zipIdx ∧ f ≠ 0) ∧
        entries[i].numBits ≤ accuracyLog ∧
        entries[i].baseline + (2 ^ entries[i].numBits - 1) <
          entries.size := by
  simp only [Fse.buildTable] at hok
  by_cases hacc : accuracyLog < Fse.minAccuracyLog
  · rw [ite_eq_left hacc] at hok
    simp [throw_eq_error, Bind.bind, Except.bind] at hok
  · rw [ite_eq_right hacc] at hok
    have ha5 : 5 ≤ accuracyLog := by
      have h5 : Fse.minAccuracyLog = 5 := rfl
      omega
    by_cases hv1 : (Fse.probPoints freqs != 2 ^ accuracyLog) = true
    · simp [hv1, throw_eq_error, Bind.bind, Except.bind] at hok
    · rw [ite_eq_right hv1] at hok
      by_cases hv2 : List.countP (fun x => x != 0) freqs < 2
      · simp [hv2, throw_eq_error, Bind.bind, Except.bind] at hok
      · rw [ite_eq_right hv2] at hok
        by_cases hv3 : (freqs.any fun f => decide (f < -1) ||
            decide (f > ((2 ^ accuracyLog : Nat) : Int))) = true
        · rw [ite_eq_left hv3] at hok
          simp [throw_eq_error, Bind.bind, Except.bind] at hok
        · rw [ite_eq_right hv3] at hok
          have hpoints : Fse.probPoints freqs = 2 ^ accuracyLog := by
            by_cases hh : Fse.probPoints freqs = 2 ^ accuracyLog
            · exact hh
            · exfalso
              apply hv1
              simp [hh]
          have hminFreq : ∀ f ∈ freqs, -1 ≤ f := by
            intro f hfmem
            by_cases hlt : f < -1
            · exfalso
              apply hv3
              rw [List.any_eq_true]
              exact ⟨f, hfmem, by simp [hlt]⟩
            · omega
          have hstepA : ∀ (x : Int × Nat) (as : List (Int × Nat))
              (st : Array (Option Nat) × Nat),
              ((x :: as).map (fun p => p.fst.natAbs)).sum <= st.snd ∧
                st.fst.size = 2 ^ accuracyLog ∧
                st.snd <= 2 ^ accuracyLog ∧
                (∀ p ∈ (x :: as), p.snd < freqs.length) ∧
                (∀ p ∈ (x :: as), p ∈ freqs.zipIdx) ∧
                (∀ (i s : Nat), st.fst[i]? = some (some s) →
                  s < freqs.length ∧
                    ∃ f, (f, s) ∈ freqs.zipIdx ∧ f ≠ 0) ∧
                (∀ i, st.snd ≤ i → i < 2 ^ accuracyLog →
                  ∃ s, st.fst[i]? = some (some s)) ∧
                (st.snd + ((freqs.zipIdx.countP
                    (fun p => p.fst == -1)) -
                  (x :: as).countP (fun p => p.fst == -1)) =
                  2 ^ accuracyLog ∧
                (x :: as).countP (fun p => p.fst == -1) ≤
                  freqs.zipIdx.countP (fun p => p.fst == -1)) →
              (fun x st => if (x.fst == -1) = true then
                st.fst.setOrImpossible (st.snd - 1) (some x.snd) >>= fun cells =>
                  pure (ForInStep.yield (cells, st.snd - 1))
              else pure (ForInStep.yield st)) x st ≠
                .error .impossible ∧
              (∀ b', (fun x st => if (x.fst == -1) = true then
                st.fst.setOrImpossible (st.snd - 1) (some x.snd) >>= fun cells =>
                  pure (ForInStep.yield (cells, st.snd - 1))
              else pure (ForInStep.yield st)) x st =
                .ok (.yield b') →
                (as.map (fun p => p.fst.natAbs)).sum <= b'.snd ∧
                  b'.fst.size = 2 ^ accuracyLog ∧
                  b'.snd <= 2 ^ accuracyLog ∧
                  (∀ p ∈ as, p.snd < freqs.length) ∧
                  (∀ p ∈ as, p ∈ freqs.zipIdx) ∧
                  (∀ (i s : Nat), b'.fst[i]? = some (some s) →
                    s < freqs.length ∧
                      ∃ f, (f, s) ∈ freqs.zipIdx ∧ f ≠ 0) ∧
                  (∀ i, b'.snd ≤ i → i < 2 ^ accuracyLog →
                    ∃ s, b'.fst[i]? = some (some s)) ∧
                  (b'.snd + ((freqs.zipIdx.countP
                      (fun p => p.fst == -1)) -
                    as.countP (fun p => p.fst == -1)) =
                    2 ^ accuracyLog ∧
                  as.countP (fun p => p.fst == -1) ≤
                    freqs.zipIdx.countP (fun p => p.fst == -1))) ∧
              ∀ b', (fun x st => if (x.fst == -1) = true then
                st.fst.setOrImpossible (st.snd - 1) (some x.snd) >>= fun cells =>
                  pure (ForInStep.yield (cells, st.snd - 1))
              else pure (ForInStep.yield st)) x st =
                .ok (.done b') →
                (([] : List (Int × Nat)).map
                    (fun p => p.fst.natAbs)).sum <= b'.snd ∧
                  b'.fst.size = 2 ^ accuracyLog ∧
                  b'.snd <= 2 ^ accuracyLog ∧
                  (∀ p ∈ ([] : List (Int × Nat)),
                    p.snd < freqs.length) ∧
                  (∀ p ∈ ([] : List (Int × Nat)),
                    p ∈ freqs.zipIdx) ∧
                  (∀ (i s : Nat), b'.fst[i]? = some (some s) →
                    s < freqs.length ∧
                      ∃ f, (f, s) ∈ freqs.zipIdx ∧ f ≠ 0) ∧
                  (∀ i, b'.snd ≤ i → i < 2 ^ accuracyLog →
                    ∃ s, b'.fst[i]? = some (some s)) ∧
                  (b'.snd + ((freqs.zipIdx.countP
                      (fun p => p.fst == -1)) -
                    ([] : List (Int × Nat)).countP
                      (fun p => p.fst == -1)) =
                    2 ^ accuracyLog ∧
                  ([] : List (Int × Nat)).countP
                      (fun p => p.fst == -1) ≤
                    freqs.zipIdx.countP (fun p => p.fst == -1)) := by
            intro x as st hP
            obtain ⟨f, s⟩ := x
            obtain ⟨hsum, hsize, hthresh, hindices, hzip, hcontent,
              hhigh, hexact, hcountle⟩ := hP
            by_cases hf : (f == -1) = true
            · have hfeq : f = -1 := by simpa using hf
              have hindex : st.snd - 1 < st.fst.size := by
                have hhead : (((f, s) :: as).map
                    (fun p => p.fst.natAbs)).sum =
                    1 + (as.map (fun p => p.fst.natAbs)).sum := by
                  simp [hfeq]
                omega
              have hcnt : ((f, s) :: as).countP
                  (fun p => p.fst == -1) =
                  as.countP (fun p => p.fst == -1) + 1 := by
                simp [List.countP_cons, hf]
              refine ⟨?_, ?_, ?_⟩
              · simp only [hf]
                refine bind_ne_impossible
                  (setOrImpossible_ne_of_lt hindex) ?_
                intro cells
                exact pure_ne_impossible _
              · intro b' hb'
                simp only [hf] at hb'
                rcases bind_ok_cases hb' with ⟨cells, hset, hpure⟩
                cases hpure
                have hcellsize : cells.size = st.fst.size := by
                  unfold Array.setOrImpossible at hset
                  rw [dif_pos hindex] at hset
                  cases hset
                  rw [Array.size_set]
                have hsetEq : cells =
                    st.fst.set (st.snd - 1) (some s) hindex := by
                  unfold Array.setOrImpossible at hset
                  rw [dif_pos hindex] at hset
                  cases hset
                  rfl
                have hhead : (((f, s) :: as).map
                    (fun p => p.fst.natAbs)).sum =
                    1 + (as.map (fun p => p.fst.natAbs)).sum := by
                  simp [hfeq]
                refine ⟨by
                  show (as.map (fun p => p.fst.natAbs)).sum ≤
                    st.snd - 1
                  omega, hcellsize.trans hsize, by
                  show st.snd - 1 ≤ 2 ^ accuracyLog
                  omega, ?_, ?_, ?_, ?_, ?_, by omega⟩
                · intro p hp
                  exact hindices p (List.mem_cons_of_mem _ hp)
                · intro p hp
                  exact hzip p (List.mem_cons_of_mem _ hp)
                · intro i s' hi
                  rw [hsetEq, Array.getElem?_set] at hi
                  by_cases hii : st.snd - 1 = i
                  · subst hii
                    rw [if_pos rfl] at hi
                    cases hi
                    exact ⟨hindices (f, s) (by simp),
                      f, hzip (f, s) (by simp), by
                      rw [hfeq]; omega⟩
                  · rw [if_neg hii] at hi
                    exact hcontent i s' hi
                · intro i hi1 hi2
                  by_cases hii : st.snd - 1 = i
                  · subst hii
                    refine ⟨s, ?_⟩
                    rw [hsetEq, Array.getElem?_set, if_pos rfl]
                  · have hi3 : st.snd ≤ i := by omega
                    obtain ⟨s', hs'⟩ := hhigh i hi3 hi2
                    refine ⟨s', ?_⟩
                    rw [hsetEq, Array.getElem?_set, if_neg hii]
                    exact hs'
                · omega
              · intro b' hb'
                simp only [hf] at hb'
                rcases bind_ok_cases hb' with ⟨cells, hset, hpure⟩
                cases hpure
            · have hf2 : (f == -1) = false := by
                cases h2 : (f == -1) with
                | false => rfl
                | true => exact absurd h2 hf
              have hcnt : ((f, s) :: as).countP
                  (fun p => p.fst == -1) =
                  as.countP (fun p => p.fst == -1) := by
                simp [List.countP_cons, hf2]
              refine ⟨?_, ?_, ?_⟩
              · simp only [hf]
                exact pure_ne_impossible _
              · intro b' hb'
                simp only [hf] at hb'
                cases hb'
                have hhead : (as.map (fun p => p.fst.natAbs)).sum <=
                    (((f, s) :: as).map (fun p => p.fst.natAbs)).sum := by
                  simp
                refine ⟨by omega, hsize, hthresh, ?_, ?_, hcontent,
                  hhigh, by omega, by omega⟩
                · intro p hp
                  exact hindices p (List.mem_cons_of_mem _ hp)
                · intro p hp
                  exact hzip p (List.mem_cons_of_mem _ hp)
              · intro b' hb'
                simp only [hf] at hb'
                cases hb'
          have hinitA :
              (freqs.zipIdx.map (fun p => p.fst.natAbs)).sum <=
                2 ^ accuracyLog ∧
              (Array.replicate (2 ^ accuracyLog) (none : Option Nat)).size =
                2 ^ accuracyLog ∧
              2 ^ accuracyLog <= 2 ^ accuracyLog ∧
              (∀ p ∈ freqs.zipIdx, p.snd < freqs.length) ∧
              (∀ p ∈ freqs.zipIdx, p ∈ freqs.zipIdx) ∧
              (∀ (i s : Nat), (Array.replicate (2 ^ accuracyLog)
                  (none : Option Nat))[i]? = some (some s) →
                s < freqs.length ∧
                  ∃ f, (f, s) ∈ freqs.zipIdx ∧ f ≠ 0) ∧
              (∀ i, 2 ^ accuracyLog ≤ i → i < 2 ^ accuracyLog →
                ∃ s, (Array.replicate (2 ^ accuracyLog)
                  (none : Option Nat))[i]? = some (some s)) ∧
              (2 ^ accuracyLog + ((freqs.zipIdx.countP
                  (fun p => p.fst == -1)) -
                freqs.zipIdx.countP (fun p => p.fst == -1)) =
                2 ^ accuracyLog) ∧
              freqs.zipIdx.countP (fun p => p.fst == -1) ≤
                freqs.zipIdx.countP (fun p => p.fst == -1) := by
            refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
            · have heq : (freqs.zipIdx.map (fun p => p.fst.natAbs)).sum =
                  2 ^ accuracyLog := by
                rw [zipIdx_points_sum, ← Fse.probPoints_eq_sum, hpoints]
              omega
            · simp
            · exact Nat.le_refl _
            · exact zipIdx_snd_lt freqs
            · intro p hp
              exact hp
            · intro i s hi
              simp [Array.getElem?_replicate] at hi
            · intro i hi1 hi2
              exfalso
              omega
            · simp
            · exact Nat.le_refl _
          rcases bind_ok_cases hok with ⟨stA, hsubA, hok⟩
          have hA := (forIn_preserves_ne (xs := freqs.zipIdx)
            (init := (Array.replicate (2 ^ accuracyLog)
              (none : Option Nat), 2 ^ accuracyLog))
            (P := fun xs st => (xs.map (fun p => p.fst.natAbs)).sum <= st.snd ∧ st.fst.size = 2 ^ accuracyLog ∧ st.snd <= 2 ^ accuracyLog ∧ (∀ p ∈ xs, p.snd < freqs.length) ∧ (∀ p ∈ xs, p ∈ freqs.zipIdx) ∧ (∀ (i s : Nat), st.fst[i]? = some (some s) → s < freqs.length ∧ ∃ f, (f, s) ∈ freqs.zipIdx ∧ f ≠ 0) ∧ (∀ i, st.snd ≤ i → i < 2 ^ accuracyLog → ∃ s, st.fst[i]? = some (some s)) ∧ (st.snd + ((freqs.zipIdx.countP (fun p => p.fst == -1)) - xs.countP (fun p => p.fst == -1)) = 2 ^ accuracyLog ∧ xs.countP (fun p => p.fst == -1) ≤ freqs.zipIdx.countP (fun p => p.fst == -1))) hstepA hinitA).2 stA hsubA
          obtain ⟨hAsize, hAle, hAcontent, hAtail, hAcount⟩ :
              stA.fst.size = 2 ^ accuracyLog ∧
                stA.snd ≤ 2 ^ accuracyLog ∧
                (∀ (i s : Nat), stA.fst[i]? = some (some s) →
                  s < freqs.length ∧
                    ∃ f, (f, s) ∈ freqs.zipIdx ∧ f ≠ 0) ∧
                (∀ i, stA.snd ≤ i → i < 2 ^ accuracyLog →
                  ∃ s, stA.fst[i]? = some (some s)) ∧
                stA.snd + (freqs.zipIdx.countP
                    (fun p => p.fst == -1) -
                  ([] : List (Int × Nat)).countP
                    (fun p => p.fst == -1)) =
                  2 ^ accuracyLog := by
            obtain ⟨-, hs2, hl2, -, -, hc2, ht2, ⟨hct2, -⟩⟩ := hA
            exact ⟨hs2, hl2, hc2, ht2, hct2⟩
          have hsumZip : (freqs.zipIdx.map
                (fun p => p.fst.natAbs)).sum = 2 ^ accuracyLog := by
            rw [zipIdx_points_sum, ← Fse.probPoints_eq_sum, hpoints]
          have hstepA2 : ∀ (x : Int × Nat) (as : List (Int × Nat))
              (st : Array (Option Nat) × Nat),
              ((x :: as).map (fun p => p.fst.natAbs)).sum ≤ st.snd ∧
                (∀ i, i < st.snd → st.fst[i]? = some none) ∧
                (st.fst.toList.countP Option.isSome +
                    (x :: as).countP (fun p => p.fst == -1) =
                  freqs.zipIdx.countP (fun p => p.fst == -1)) ∧
                st.fst.size = 2 ^ accuracyLog ∧
                st.snd ≤ 2 ^ accuracyLog →
              (fun x st => if (x.fst == -1) = true then
                st.fst.setOrImpossible (st.snd - 1) (some x.snd) >>= fun cells =>
                  pure (ForInStep.yield (cells, st.snd - 1))
              else pure (ForInStep.yield st)) x st ≠
                .error .impossible ∧
              (∀ b', (fun x st => if (x.fst == -1) = true then
                st.fst.setOrImpossible (st.snd - 1) (some x.snd) >>= fun cells =>
                  pure (ForInStep.yield (cells, st.snd - 1))
              else pure (ForInStep.yield st)) x st =
                .ok (.yield b') →
                (as.map (fun p => p.fst.natAbs)).sum ≤ b'.snd ∧
                  (∀ i, i < b'.snd → b'.fst[i]? = some none) ∧
                  (b'.fst.toList.countP Option.isSome +
                      as.countP (fun p => p.fst == -1) =
                    freqs.zipIdx.countP (fun p => p.fst == -1)) ∧
                  b'.fst.size = 2 ^ accuracyLog ∧
                  b'.snd ≤ 2 ^ accuracyLog) ∧
              ∀ b', (fun x st => if (x.fst == -1) = true then
                st.fst.setOrImpossible (st.snd - 1) (some x.snd) >>= fun cells =>
                  pure (ForInStep.yield (cells, st.snd - 1))
              else pure (ForInStep.yield st)) x st =
                .ok (.done b') →
                (([] : List (Int × Nat)).map
                    (fun p => p.fst.natAbs)).sum ≤ b'.snd ∧
                  (∀ i, i < b'.snd → b'.fst[i]? = some none) ∧
                  (b'.fst.toList.countP Option.isSome +
                      ([] : List (Int × Nat)).countP
                        (fun p => p.fst == -1) =
                    freqs.zipIdx.countP (fun p => p.fst == -1)) ∧
                  b'.fst.size = 2 ^ accuracyLog ∧
                  b'.snd ≤ 2 ^ accuracyLog := by
            intro x as st hP
            obtain ⟨f, s⟩ := x
            obtain ⟨hsum2, hbelow, hfilled, hsize2, hle2⟩ := hP
            by_cases hf : (f == -1) = true
            · have hfeq : f = -1 := by simpa using hf
              have hhead : (((f, s) :: as).map
                    (fun p => p.fst.natAbs)).sum =
                  1 + (as.map (fun p => p.fst.natAbs)).sum := by
                simp [hfeq]
              have hge1 : 1 ≤ st.snd := by omega
              have hindex : st.snd - 1 < st.fst.size := by omega
              have hcnt : ((f, s) :: as).countP
                  (fun p => p.fst == -1) =
                  as.countP (fun p => p.fst == -1) + 1 := by
                simp [List.countP_cons, hf]
              refine ⟨?_, ?_, ?_⟩
              · simp only [hf]
                refine bind_ne_impossible
                  (setOrImpossible_ne_of_lt hindex) ?_
                intro cells
                exact pure_ne_impossible _
              · intro b' hb'
                simp only [hf] at hb'
                rcases bind_ok_cases hb' with ⟨cells, hset, hpure⟩
                cases hpure
                have hsetEq : cells =
                    st.fst.set (st.snd - 1) (some s) hindex := by
                  unfold Array.setOrImpossible at hset
                  rw [dif_pos hindex] at hset
                  cases hset
                  rfl
                have hcell : st.fst[st.snd - 1]? = some none :=
                  hbelow (st.snd - 1) (by omega)
                refine ⟨by omega, ?_, ?_, ?_, by omega⟩
                · intro i hi
                  rw [hsetEq, Array.getElem?_set]
                  by_cases hii : st.snd - 1 = i
                  · omega
                  · rw [if_neg hii]
                    exact hbelow i (by omega)
                · rw [hsetEq, countP_isSome_set hindex s hcell]
                  omega
                · rw [hsetEq, Array.size_set]
                  exact hsize2
              · intro b' hb'
                simp only [hf] at hb'
                rcases bind_ok_cases hb' with ⟨cells, hset, hpure⟩
                cases hpure
            · have hf2 : (f == -1) = false := by
                cases h2 : (f == -1) with
                | false => rfl
                | true => exact absurd h2 hf
              have hcnt : ((f, s) :: as).countP
                  (fun p => p.fst == -1) =
                  as.countP (fun p => p.fst == -1) := by
                simp [List.countP_cons, hf2]
              refine ⟨?_, ?_, ?_⟩
              · simp only [hf]
                exact pure_ne_impossible _
              · intro b' hb'
                simp only [hf] at hb'
                cases hb'
                have hhead : (as.map (fun p => p.fst.natAbs)).sum <=
                    (((f, s) :: as).map
                      (fun p => p.fst.natAbs)).sum := by
                  simp
                exact ⟨by omega, hbelow, by omega, hsize2, hle2⟩
              · intro b' hb'
                simp only [hf] at hb'
                cases hb'
          have hinitA2 :
              (freqs.zipIdx.map (fun p => p.fst.natAbs)).sum ≤
                2 ^ accuracyLog ∧
              (∀ i, i < 2 ^ accuracyLog →
                (Array.replicate (2 ^ accuracyLog)
                  (none : Option Nat))[i]? = some none) ∧
              ((Array.replicate (2 ^ accuracyLog)
                    (none : Option Nat)).toList.countP
                  Option.isSome +
                freqs.zipIdx.countP (fun p => p.fst == -1) =
                freqs.zipIdx.countP (fun p => p.fst == -1)) ∧
              (Array.replicate (2 ^ accuracyLog)
                (none : Option Nat)).size = 2 ^ accuracyLog ∧
              2 ^ accuracyLog ≤ 2 ^ accuracyLog := by
            refine ⟨by omega, ?_, ?_, by simp, Nat.le_refl _⟩
            · intro i hi
              simp [Array.getElem?_replicate, hi]
            · simp [Array.toList_replicate, List.countP_replicate]
          have hA2 := (forIn_preserves_ne (xs := freqs.zipIdx)
            (init := (Array.replicate (2 ^ accuracyLog)
              (none : Option Nat), 2 ^ accuracyLog))
            (P := fun xs st =>
              (xs.map (fun p => p.fst.natAbs)).sum ≤ st.snd ∧
                (∀ i, i < st.snd → st.fst[i]? = some none) ∧
                (st.fst.toList.countP Option.isSome +
                    xs.countP (fun p => p.fst == -1) =
                  freqs.zipIdx.countP (fun p => p.fst == -1)) ∧
                st.fst.size = 2 ^ accuracyLog ∧
                st.snd ≤ 2 ^ accuracyLog)
            hstepA2 hinitA2).2 stA hsubA
          obtain ⟨hbelowA, hfilledA⟩ :
              (∀ i, i < stA.snd → stA.fst[i]? = some none) ∧
                stA.fst.toList.countP Option.isSome =
                  freqs.zipIdx.countP (fun p => p.fst == -1) := by
            obtain ⟨-, hb2, hf2, -, -⟩ := hA2
            exact ⟨hb2, by simpa using hf2⟩
          have key : ∀ (a b : Nat),
              (a % 2 ^ accuracyLog + b) % 2 ^ accuracyLog =
                (a + b) % 2 ^ accuracyLog := by
            intro a b
            rw [Nat.add_mod, Nat.mod_mod, ← Nat.add_mod]
          have hcop : Nat.Coprime
              (2 ^ accuracyLog / 2 + 2 ^ accuracyLog / 8 + 3)
              (2 ^ accuracyLog) := step_coprime_two_pow ha5
          have hSpos : 0 < 2 ^ accuracyLog :=
            Nat.pow_pos (by decide)
          have hinitB :
              stA.fst.size = 2 ^ accuracyLog ∧
              (((List.range (2 ^ accuracyLog)).map
                  (fun k => (k * (2 ^ accuracyLog / 2 +
                      2 ^ accuracyLog / 8 + 3)) &&&
                    (2 ^ accuracyLog - 1))).filter
                    (fun pos => pos < stA.snd)).Nodup ∧
              (∀ y ∈ (((List.range (2 ^ accuracyLog)).map
                  (fun k => (k * (2 ^ accuracyLog / 2 +
                      2 ^ accuracyLog / 8 + 3)) &&&
                    (2 ^ accuracyLog - 1))).filter
                    (fun pos => pos < stA.snd)), y < stA.snd) ∧
              (∀ y ∈ (((List.range (2 ^ accuracyLog)).map
                  (fun k => (k * (2 ^ accuracyLog / 2 +
                      2 ^ accuracyLog / 8 + 3)) &&&
                    (2 ^ accuracyLog - 1))).filter
                    (fun pos => pos < stA.snd)),
                stA.fst[y]? = some none) ∧
              (∀ p ∈ freqs.zipIdx, p ∈ freqs.zipIdx) ∧
              (∀ (i s : Nat), stA.fst[i]? = some (some s) →
                s < freqs.length ∧
                  ∃ f, (f, s) ∈ freqs.zipIdx ∧ f ≠ 0) ∧
              (∀ i, stA.snd ≤ i → i < 2 ^ accuracyLog →
                ∃ s, stA.fst[i]? = some (some s)) ∧
              stA.fst.toList.countP Option.isSome +
                  (((List.range (2 ^ accuracyLog)).map
                    (fun k => (k * (2 ^ accuracyLog / 2 +
                        2 ^ accuracyLog / 8 + 3)) &&&
                      (2 ^ accuracyLog - 1))).filter
                      (fun pos => pos < stA.snd)).length =
                2 ^ accuracyLog ∧
              (((List.range (2 ^ accuracyLog)).map
                  (fun k => (k * (2 ^ accuracyLog / 2 +
                      2 ^ accuracyLog / 8 + 3)) &&&
                    (2 ^ accuracyLog - 1))).filter
                    (fun pos => pos < stA.snd)).length =
                (freqs.zipIdx.map
                  (fun p => if p.fst > 0 then p.fst.toNat
                    else 0)).sum := by
            have hlenPos : (((List.range (2 ^ accuracyLog)).map
                  (fun k => (k * (2 ^ accuracyLog / 2 +
                      2 ^ accuracyLog / 8 + 3)) &&&
                    (2 ^ accuracyLog - 1))).filter
                    (fun pos => pos < stA.snd)).length =
                stA.snd :=
              spreadPositions_length hcop hAle
            have hAcount' : stA.snd + freqs.zipIdx.countP
                  (fun p => p.fst == -1) = 2 ^ accuracyLog := by
              simpa using hAcount
            have hrem := remPos_add_countP_neg freqs.zipIdx
              (fun p hp => hminFreq p.fst
                (zipIdx_fst_mem freqs p hp))
            refine ⟨hAsize, spreadPositions_nodup hcop, ?_, ?_,
              fun p hp => hp, hAcontent, hAtail, by omega,
              by omega⟩
            · intro y hy
              exact of_decide_eq_true (List.mem_filter.mp hy).2
            · intro y hy
              exact hbelowA y
                (of_decide_eq_true (List.mem_filter.mp hy).2)
          rcases bind_ok_cases hok with ⟨stB, hsubB, hok⟩
          have hloopB := forIn_preserves_ne
            (xs := freqs.zipIdx)
            (init := (stA.fst,
              ((List.range (2 ^ accuracyLog)).map
                  (fun k => (k * (2 ^ accuracyLog / 2 +
                      2 ^ accuracyLog / 8 + 3)) &&&
                    (2 ^ accuracyLog - 1))).filter
                    (fun pos => pos < stA.snd)))
            (P := fun xs st =>
              st.fst.size = 2 ^ accuracyLog ∧
              st.snd.Nodup ∧
              (∀ y ∈ st.snd, y < stA.snd) ∧
              (∀ y ∈ st.snd, st.fst[y]? = some none) ∧
              (∀ p ∈ xs, p ∈ freqs.zipIdx) ∧
              (∀ (i s : Nat), st.fst[i]? = some (some s) →
                s < freqs.length ∧
                  ∃ f, (f, s) ∈ freqs.zipIdx ∧ f ≠ 0) ∧
              (∀ i, stA.snd ≤ i → i < 2 ^ accuracyLog →
                ∃ s, st.fst[i]? = some (some s)) ∧
              st.fst.toList.countP Option.isSome +
                  st.snd.length =
                2 ^ accuracyLog ∧
              st.snd.length = (xs.map
                  (fun p => if p.fst > 0 then p.fst.toNat
                    else 0)).sum)
            (step := fun (x : Int × Nat)
                (st : Array (Option Nat) × List Nat) =>
              if x.fst > 0 then do
                let s ← forIn (List.range x.fst.toNat)
                  (st.fst, st.snd)
                  (fun (_ : Nat)
                      (st2 : Array (Option Nat) × List Nat) =>
                    match st2.snd with
                    | [] => do
                      throw DecodeError.impossible
                      pure (ForInStep.yield (st2.fst, st2.snd))
                    | pos :: rest => do
                      let cells ← st2.fst.setOrImpossible pos
                        (some x.snd)
                      pure (ForInStep.yield (cells, rest)))
                pure (ForInStep.yield (s.fst, s.snd))
              else pure (ForInStep.yield (st.fst, st.snd)))
            (by
              intro x as st hP
              obtain ⟨hsize, hnodup, hlt, hempty, hmem, hcontent,
                htail, hcount, hlenEq⟩ := hP
              by_cases hf : x.fst > 0
              · have hxmem : x ∈ freqs.zipIdx :=
                  hmem x (by simp)
                have hxsnd : x.snd < freqs.length :=
                  zipIdx_snd_lt freqs x hxmem
                have hinitIn :
                    st.fst.size = 2 ^ accuracyLog ∧
                    st.snd.Nodup ∧
                    (∀ y ∈ st.snd, y < stA.snd) ∧
                    (∀ y ∈ st.snd, st.fst[y]? = some none) ∧
                    (∀ (i s : Nat), st.fst[i]? =
                        some (some s) →
                      s < freqs.length ∧
                        ∃ f, (f, s) ∈ freqs.zipIdx ∧ f ≠ 0) ∧
                    (∀ i, stA.snd ≤ i → i < 2 ^ accuracyLog →
                      ∃ s, st.fst[i]? = some (some s)) ∧
                    st.fst.toList.countP Option.isSome +
                        st.snd.length =
                      2 ^ accuracyLog ∧
                    st.snd.length =
                      (List.range x.fst.toNat).length +
                        (as.map (fun p => if p.fst > 0
                          then p.fst.toNat else 0)).sum := by
                  refine ⟨hsize, hnodup, hlt, hempty, hcontent,
                    htail, hcount, ?_⟩
                  rw [List.length_range]
                  have hsum : ((x :: as).map
                        (fun p => if p.fst > 0
                          then p.fst.toNat else 0)).sum =
                      x.fst.toNat + (as.map
                        (fun p => if p.fst > 0
                          then p.fst.toNat else 0)).sum := by
                    simp [hf]
                  omega
                have hinner := forIn_preserves_ne
                  (xs := List.range x.fst.toNat)
                  (init := (st.fst, st.snd))
                  (P := fun l st2 =>
                    st2.fst.size = 2 ^ accuracyLog ∧
                    st2.snd.Nodup ∧
                    (∀ y ∈ st2.snd, y < stA.snd) ∧
                    (∀ y ∈ st2.snd, st2.fst[y]? = some none) ∧
                    (∀ (i s : Nat), st2.fst[i]? =
                        some (some s) →
                      s < freqs.length ∧
                        ∃ f, (f, s) ∈ freqs.zipIdx ∧ f ≠ 0) ∧
                    (∀ i, stA.snd ≤ i → i < 2 ^ accuracyLog →
                      ∃ s, st2.fst[i]? = some (some s)) ∧
                    st2.fst.toList.countP Option.isSome +
                        st2.snd.length =
                      2 ^ accuracyLog ∧
                    st2.snd.length = l.length + (as.map
                        (fun p => if p.fst > 0
                          then p.fst.toNat else 0)).sum)
                  (step := fun (_ : Nat)
                      (st2 : Array (Option Nat) × List Nat) =>
                    match st2.snd with
                    | [] => do
                      throw DecodeError.impossible
                      pure (ForInStep.yield (st2.fst, st2.snd))
                    | pos :: rest => do
                      let cells ← st2.fst.setOrImpossible pos
                        (some x.snd)
                      pure (ForInStep.yield (cells, rest)))
                  (by
                    intro a asIn st2 hQ
                    obtain ⟨hsize2, hnodup2, hlt2, hempty2,
                      hcontent2, htail2, hcount2, hlen2⟩ := hQ
                    obtain ⟨pos, rest, hsc⟩ :
                        ∃ pos rest, st2.snd = pos :: rest := by
                      cases h0 : st2.snd with
                      | nil =>
                        exfalso
                        simp only [h0, List.length_nil,
                          List.length_cons] at hlen2
                        omega
                      | cons p r => exact ⟨p, r, rfl⟩
                    have hposmem : pos ∈ st2.snd := by
                      rw [hsc]; simp
                    have hposlt : pos < stA.snd := hlt2 pos hposmem
                    have hpossize : pos < st2.fst.size := by
                      rw [hsize2]; omega
                    have hcell : st2.fst[pos]? = some none :=
                      hempty2 pos hposmem
                    have hnd : (pos :: rest).Nodup := by
                      rw [← hsc]; exact hnodup2
                    have hnotin : pos ∉ rest :=
                      (List.nodup_cons.mp hnd).1
                    have hlenSc : st2.snd.length =
                        rest.length + 1 := by
                      rw [hsc]; simp
                    refine ⟨?_, ?_, ?_⟩
                    · rw [hsc]
                      exact bind_ne_impossible
                        (setOrImpossible_ne_of_lt hpossize)
                        (fun _ => pure_ne_impossible _)
                    · intro b' hb'
                      rw [hsc] at hb'
                      rcases bind_ok_cases hb' with
                        ⟨cells, hset, hpure⟩
                      cases hpure
                      have hsetEq : cells =
                          st2.fst.set pos (some x.snd)
                            hpossize := by
                        unfold Array.setOrImpossible at hset
                        rw [dif_pos hpossize] at hset
                        cases hset
                        rfl
                      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
                      · rw [hsetEq, Array.size_set]
                        exact hsize2
                      · exact (List.nodup_cons.mp hnd).2
                      · intro y hy
                        exact hlt2 y (by
                          rw [hsc]
                          exact List.mem_cons_of_mem pos hy)
                      · intro y hy
                        rw [hsetEq, Array.getElem?_set]
                        rw [if_neg (by
                          intro h; subst h; exact hnotin hy)]
                        exact hempty2 y (by
                          rw [hsc]
                          exact List.mem_cons_of_mem pos hy)
                      · intro i s hi
                        by_cases hpi : pos = i
                        · rw [hsetEq, Array.getElem?_set,
                            if_pos hpi] at hi
                          cases hi
                          exact ⟨hxsnd, x.fst, hxmem, by omega⟩
                        · rw [hsetEq, Array.getElem?_set,
                            if_neg hpi] at hi
                          exact hcontent2 i s hi
                      · intro i hi1 hi2
                        obtain ⟨s, hs⟩ := htail2 i hi1 hi2
                        refine ⟨s, ?_⟩
                        rw [hsetEq, Array.getElem?_set,
                          if_neg (by omega : pos ≠ i)]
                        exact hs
                      · dsimp only
                        rw [hsetEq,
                          countP_isSome_set hpossize x.snd hcell]
                        omega
                      · dsimp only
                        have hlenCons : (a :: asIn).length =
                            asIn.length + 1 := List.length_cons
                        omega
                    · intro b' hb'
                      rw [hsc] at hb'
                      rcases bind_ok_cases hb' with
                        ⟨cells, hset, hrest⟩
                      cases hrest)
                  hinitIn
                refine ⟨?_, ?_, ?_⟩
                · simp only [hf]
                  exact bind_ne_impossible hinner.1
                    (fun _ => pure_ne_impossible _)
                · intro b' hb'
                  simp only [hf] at hb'
                  rcases bind_ok_cases hb' with
                    ⟨st2, hinnerEq, hpure⟩
                  cases hpure
                  obtain ⟨hsize2, hnodup2, hlt2, hempty2,
                    hcontent2, htail2, hcount2, hlen2⟩ :=
                    hinner.2 st2 hinnerEq
                  refine ⟨hsize2, hnodup2, hlt2, hempty2, ?_,
                    hcontent2, htail2, hcount2, by
                    simpa using hlen2⟩
                  intro p hp
                  exact hmem p (List.mem_cons_of_mem _ hp)
                · intro b' hb'
                  simp only [hf] at hb'
                  rcases bind_ok_cases hb' with
                    ⟨st2, hinnerEq, hpure⟩
                  cases hpure
              · refine ⟨?_, ?_, ?_⟩
                · simp only [hf]
                  exact pure_ne_impossible _
                · intro b' hb'
                  simp only [hf] at hb'
                  cases hb'
                  refine ⟨hsize, hnodup, hlt, hempty, ?_,
                    hcontent, htail, hcount, ?_⟩
                  · intro p hp
                    exact hmem p (List.mem_cons_of_mem _ hp)
                  · have hrem : ((x :: as).map
                          (fun p => if p.fst > 0
                            then p.fst.toNat else 0)).sum =
                        (as.map (fun p => if p.fst > 0
                            then p.fst.toNat else 0)).sum := by
                      simp [hf]
                    dsimp only at hlenEq ⊢
                    omega
                · intro b' hb'
                  simp only [hf] at hb'
                  cases hb')
            hinitB
          have hB := hloopB.2 stB hsubB
          obtain ⟨hBsize, -, -, -, -, hBcontent, -, hBcount,
            hBlen⟩ := hB
          have hBfilled :
              stB.fst.toList.countP Option.isSome =
                2 ^ accuracyLog := by
            have hlen0 : stB.snd.length = 0 := by
              simpa using hBlen
            omega
          have hcellsFilled : ∀ i, i < 2 ^ accuracyLog →
              ∃ s, stB.fst[i]? = some (some s) :=
            fun i hi => filled_of_countP_eq
              (by rw [hBfilled]; exact hBsize.symm)
              (by rw [hBsize]; exact hi)
          by_cases hpos : (!stB.snd.isEmpty) = true
          · exfalso
            have hlen0 : stB.snd.length = 0 := by
              simpa using hBlen
            have hnil : stB.snd = [] :=
              List.eq_nil_of_length_eq_zero hlen0
            rw [hnil] at hpos
            simp at hpos
          · rw [ite_eq_right hpos] at hok
            have hinitC :
                ((freqs.map
                    (fun f => if (f == -1) = true then 1
                      else f.toNat)).toArray,
                  ([] : List Fse.Entry)).fst.size =
                  freqs.length ∧
                (∀ s c, ((freqs.map
                    (fun f => if (f == -1) = true then 1
                      else f.toNat)).toArray)[s]? =
                    some c →
                  s < freqs.length ∧
                    c ≤ 2 ^ accuracyLog +
                      ([] : List Fse.Entry).length ∧
                    ((∃ f, (f, s) ∈ freqs.zipIdx ∧ f ≠ 0) →
                      1 ≤ c)) ∧
                (∀ e ∈ ([] : List Fse.Entry),
                  e.symbol < freqs.length ∧
                    (∃ f, (f, e.symbol) ∈ freqs.zipIdx ∧
                      f ≠ 0) ∧
                    e.numBits ≤ accuracyLog ∧
                    e.baseline + (2 ^ e.numBits - 1) <
                      2 ^ accuracyLog) ∧
                ([] : List Fse.Entry).length +
                    (List.range (2 ^ accuracyLog)).length =
                  2 ^ accuracyLog ∧
                ∀ i ∈ List.range (2 ^ accuracyLog),
                  i < 2 ^ accuracyLog := by
              have hsizeC : ((freqs.map
                    (fun f => if (f == -1) = true then 1
                      else f.toNat)).toArray).size =
                  freqs.length := by
                simp [List.size_toArray]
              refine ⟨hsizeC, ?_, fun e he =>
                (List.not_mem_nil he).elim, by simp, ?_⟩
              · intro s c hget
                have hget2 : (freqs.map
                    (fun f => if (f == -1) = true then 1
                      else f.toNat))[s]? = some c := by
                  have h1 := hget
                  rw [← Array.getElem?_toList,
                    List.toList_toArray] at h1
                  exact h1
                have hslt : s < freqs.length := by
                  have h :=
                    (List.getElem?_eq_some_iff.mp hget2).1
                  rwa [List.length_map] at h
                have hfs : freqs[s]? =
                    some (freqs[s]'hslt) :=
                  List.getElem?_eq_getElem hslt
                have hcEq : c =
                    (if (freqs[s] == -1) = true then 1
                      else (freqs[s]).toNat) := by
                  rw [List.getElem?_map, hfs] at hget2
                  simpa using hget2.symm
                have hle : (freqs[s]).natAbs ≤
                    2 ^ accuracyLog := by
                  have h1 := natAbs_le_sum (freqs[s]) freqs
                    (List.getElem_mem hslt)
                  rw [← Fse.probPoints_eq_sum, hpoints] at h1
                  exact h1
                refine ⟨hslt, ?_, ?_⟩
                · show c ≤ 2 ^ accuracyLog + 0
                  rw [hcEq]
                  by_cases hneg : (freqs[s] == -1) = true
                  · rw [if_pos hneg]
                    have hfseq : freqs[s] = -1 := by
                      simpa using hneg
                    have hna : (freqs[s]).natAbs = 1 := by
                      rw [hfseq]
                      rfl
                    omega
                  · rw [if_neg hneg]
                    have htn : (freqs[s]).toNat ≤
                        (freqs[s]).natAbs := by omega
                    omega
                · intro hnz
                  rw [hcEq]
                  by_cases hneg : (freqs[s] == -1) = true
                  · rw [if_pos hneg]
                    exact Nat.le_refl _
                  · rw [if_neg hneg]
                    obtain ⟨f, hfmem, hfne⟩ := hnz
                    have hfseq : freqs[s] = f := by
                      have h1 := zipIdx_fst_getElem? freqs f s
                        hfmem
                      rw [hfs] at h1
                      exact Option.some.inj h1
                    have hfge : -1 ≤ f := by
                      have hmem : freqs[s] ∈ freqs :=
                        List.getElem_mem hslt
                      rw [hfseq] at hmem
                      exact hminFreq f hmem
                    have hfne1 : freqs[s] ≠ -1 := by
                      intro hc
                      apply hneg
                      simp [hc]
                    rw [hfseq]
                    omega
              · intro i hi
                exact List.mem_range.mp hi
            have hloopC := forIn_preserves_ne
              (xs := List.range (2 ^ accuracyLog))
              (init := ((freqs.map
                  (fun f => if (f == -1) = true then 1
                    else f.toNat)).toArray,
                ([] : List Fse.Entry)))
              (P := fun l st =>
                st.fst.size = freqs.length ∧
                (∀ s c, st.fst[s]? = some c →
                  s < freqs.length ∧
                    c ≤ 2 ^ accuracyLog + st.snd.length ∧
                    ((∃ f, (f, s) ∈ freqs.zipIdx ∧ f ≠ 0) →
                      1 ≤ c)) ∧
                (∀ e ∈ st.snd, e.symbol < freqs.length ∧
                  (∃ f, (f, e.symbol) ∈ freqs.zipIdx ∧
                    f ≠ 0) ∧
                  e.numBits ≤ accuracyLog ∧
                  e.baseline + (2 ^ e.numBits - 1) <
                    2 ^ accuracyLog) ∧
                st.snd.length + l.length = 2 ^ accuracyLog ∧
                ∀ i ∈ l, i < 2 ^ accuracyLog)
              (step := fun (i : Nat)
                  (st : Array Nat × List Fse.Entry) =>
                match stB.fst[i]? with
                | some (some sym) =>
                  match st.fst[sym]? with
                  | some next =>
                    st.fst.setOrImpossible sym (next + 1) >>=
                      fun counters =>
                      pure (ForInStep.yield (counters,
                        { symbol := sym,
                          numBits := accuracyLog -
                            Fse.highestBit next,
                          baseline := (next <<<
                              (accuracyLog -
                                Fse.highestBit next)) -
                            2 ^ accuracyLog } :: st.snd))
                  | none => throw .impossible
                | _ => throw .impossible)
              (by
                intro i asC st hP
                obtain ⟨hctrSize, hctr, hentries, hlen,
                  hrange⟩ := hP
                have hi : i < 2 ^ accuracyLog :=
                  hrange i (by simp)
                cases hcell : stB.fst[i]? with
                | none =>
                  refine ⟨?_, ?_, ?_⟩ <;>
                    (exfalso
                     obtain ⟨s, hs⟩ := hcellsFilled i hi
                     rw [hcell] at hs
                     cases hs)
                | some cell =>
                  cases cell with
                  | none =>
                    refine ⟨?_, ?_, ?_⟩ <;>
                      (exfalso
                       obtain ⟨s, hs⟩ := hcellsFilled i hi
                       rw [hcell] at hs
                       cases hs)
                  | some sym =>
                    obtain ⟨hsymlt, hsymnz⟩ :=
                      hBcontent i sym hcell
                    cases hctr2 : st.fst[sym]? with
                    | none =>
                      refine ⟨?_, ?_, ?_⟩ <;>
                        (exfalso
                         have hsome : st.fst[sym]? =
                             some (st.fst[sym]'(by
                               rw [hctrSize]
                               exact hsymlt)) :=
                           Array.getElem?_eq_getElem (by
                             rw [hctrSize]
                             exact hsymlt)
                         rw [hctr2] at hsome
                         cases hsome)
                    | some next =>
                      have hsymlt2 : sym < st.fst.size :=
                        (Array.getElem?_eq_some_iff.mp
                          hctr2).1
                      obtain ⟨-, hnextle, hnextge⟩ :=
                        hctr sym next hctr2
                      have hnextpos : 1 ≤ next :=
                        hnextge hsymnz
                      have hlenlt : st.snd.length <
                          2 ^ accuracyLog := by
                        simp only [List.length_cons] at hlen
                        omega
                      have hk : Fse.highestBit next =
                          Nat.log2 next := rfl
                      have h2k : 2 ^ Nat.log2 next ≤ next :=
                        (Nat.le_log2 (by omega)).mp
                          (Nat.le_refl _)
                      have hlt2 : next <
                          2 ^ (Nat.log2 next + 1) :=
                        (Nat.log2_lt (by omega)).mp
                          (Nat.lt_succ_self _)
                      have hbase : (next <<<
                            (accuracyLog -
                              Fse.highestBit next)) -
                          2 ^ accuracyLog +
                          (2 ^ (accuracyLog -
                              Fse.highestBit next) - 1) <
                          2 ^ accuracyLog := by
                        by_cases hkle :
                            Nat.log2 next ≤ accuracyLog
                        · have hprod : next * 2 ^
                                (accuracyLog -
                                  Nat.log2 next) ≤
                                2 ^ (accuracyLog + 1) -
                                  2 ^ (accuracyLog -
                                    Nat.log2 next) := by
                            have h1 : next * 2 ^
                                  (accuracyLog -
                                    Nat.log2 next) ≤
                                  (2 ^ (Nat.log2 next + 1) -
                                    1) * 2 ^ (accuracyLog -
                                      Nat.log2 next) :=
                              Nat.mul_le_mul_right _ (by omega)
                            have h2 : (2 ^ (Nat.log2 next + 1) -
                                  1) * 2 ^ (accuracyLog -
                                    Nat.log2 next) =
                                  2 ^ (accuracyLog + 1) -
                                    2 ^ (accuracyLog -
                                      Nat.log2 next) := by
                              rw [Nat.sub_mul, Nat.one_mul,
                                ← Nat.pow_add]
                              have hsum : Nat.log2 next + 1 +
                                    (accuracyLog -
                                      Nat.log2 next) =
                                  accuracyLog + 1 := by omega
                              rw [hsum]
                            omega
                          have hpow1 : 2 ^ (accuracyLog + 1) =
                              2 ^ accuracyLog * 2 := by
                            rw [Nat.pow_succ]
                          have hle2 : 2 ^ (accuracyLog -
                                Fse.highestBit next) ≤
                                next * 2 ^ (accuracyLog -
                                  Fse.highestBit next) := by
                            rw [hk]
                            calc 2 ^ (accuracyLog -
                                  Nat.log2 next) =
                                  1 * 2 ^ (accuracyLog -
                                    Nat.log2 next) :=
                                (Nat.one_mul _).symm
                              _ ≤ next * 2 ^ (accuracyLog -
                                    Nat.log2 next) :=
                                Nat.mul_le_mul_right _
                                  hnextpos
                          rw [hk] at hle2
                          have hKle : 2 ^ (accuracyLog -
                                Nat.log2 next) ≤
                              2 ^ accuracyLog :=
                            Nat.pow_le_pow_right (by decide)
                              (Nat.sub_le _ _)
                          have hKpos : 0 < 2 ^ (accuracyLog -
                              Nat.log2 next) :=
                            Nat.pow_pos (by decide)
                          have hPpos : 0 < 2 ^ accuracyLog :=
                            Nat.pow_pos (by decide)
                          rw [hk, Nat.shiftLeft_eq]
                          omega
                        · have hnb0 : accuracyLog -
                                Fse.highestBit next = 0 := by
                            rw [hk]
                            omega
                          rw [hnb0]
                          simp only [Nat.pow_zero,
                            Nat.sub_self, Nat.add_zero]
                          have hshift : (next <<< 0) =
                              next := by
                            simp [Nat.shiftLeft_eq]
                          rw [hshift]
                          omega
                      refine ⟨?_, ?_, ?_⟩
                      · simp only [hcell, hctr2]
                        exact bind_ne_impossible
                          (setOrImpossible_ne_of_lt hsymlt2)
                          (fun _ => pure_ne_impossible _)
                      · intro b' hb'
                        simp only [hcell, hctr2] at hb'
                        rcases bind_ok_cases hb' with
                          ⟨counters, hset, hpure⟩
                        cases hpure
                        have hsetEq : counters =
                            st.fst.set sym (next + 1)
                              hsymlt2 := by
                          unfold Array.setOrImpossible
                            at hset
                          rw [dif_pos hsymlt2] at hset
                          cases hset
                          rfl
                        refine ⟨?_, ?_, ?_, ?_, ?_⟩
                        · rw [hsetEq, Array.size_set]
                          exact hctrSize
                        · intro s c hc
                          rw [hsetEq,
                            Array.getElem?_set] at hc
                          by_cases hss : sym = s
                          · subst hss
                            rw [if_pos rfl] at hc
                            cases hc
                            refine ⟨hsymlt, ?_, by
                              intro _
                              omega⟩
                            simp only [List.length_cons]
                            omega
                          · rw [if_neg hss] at hc
                            obtain ⟨h1, h2, h3⟩ :=
                              hctr s c hc
                            refine ⟨h1, ?_, h3⟩
                            simp only [List.length_cons]
                            omega
                        · intro e he
                          rcases List.mem_cons.mp he with
                            rfl | he
                          · exact ⟨hsymlt, hsymnz,
                              Nat.sub_le _ _, hbase⟩
                          · exact hentries e he
                        · simp only [List.length_cons] at hlen ⊢
                          omega
                        · intro j hj
                          exact hrange j
                            (List.mem_cons_of_mem _ hj)
                      · intro b' hb'
                        simp only [hcell, hctr2] at hb'
                        rcases bind_ok_cases hb' with
                          ⟨counters, hset, hpure⟩
                        cases hpure)
              hinitC
            rcases bind_ok_cases hok with ⟨stC, hsubC, hok⟩
            have hC := hloopC.2 stC hsubC
            obtain ⟨-, -, hCentries, hClen, -⟩ := hC
            cases hok
            have hClen' : stC.snd.length =
                2 ^ accuracyLog := by
              simpa using hClen
            have hsize : stC.snd.reverse.toArray.size =
                2 ^ accuracyLog := by
              rw [List.size_toArray, List.length_reverse]
              exact hClen'
            refine ⟨stC.snd.reverse.toArray, rfl, hsize, ?_⟩
            intro i hi
            have hmem : stC.snd.reverse.toArray[i] ∈
                stC.snd := by
              have h1 : stC.snd.reverse.toArray[i] ∈
                  stC.snd.reverse.toArray :=
                Array.getElem_mem hi
              have h3 : stC.snd.reverse.toArray[i] ∈
                  (stC.snd.reverse.toArray).toList := by
                simpa using h1
              rw [List.toList_toArray] at h3
              exact List.mem_reverse.mp h3
            obtain ⟨hsym, hf, hnb, hbase⟩ :=
              hCentries _ hmem
            exact ⟨hsym, hf, hnb, by
              rw [hsize]
              exact hbase⟩

/-- One pass of the zero-run flag loop in `Fse.decodeTable`,
restated as a stand-alone step function so the loop invariant can
be stated about it. It is definitionally the step that the `for`
loop in `Fse.decodeTable` elaborates to; it exists only so the
proofs below can name it. -/
def Fse.decodeTableFlagsStep :
    Nat → Bits.ForwardBits × Nat × List Int × Nat →
      DecodeResult
        (ForInStep (Bits.ForwardBits × Nat × List Int × Nat)) :=
  fun _ rst => do
    let mut r : Bits.ForwardBits := rst.1
    let mut symb : Nat := rst.2.1
    let mut freqs : List Int := rst.2.2.1
    let mut rep : Nat := rst.2.2.2
    if rep != 3 then
      pure (ForInStep.done (r, symb, freqs, rep))
    else
      let (rep', r') ← (r.readBits 2)
      r := r'
      rep := rep'
      for _ in List.range rep do
        freqs := freqs ++ [0]
        symb := symb + 1
      pure (ForInStep.yield (r, symb, freqs, rep))

/-- One pass of the table-description loop in `Fse.decodeTable`,
restated as a stand-alone step function (same role as
`Fse.decodeTableFlagsStep` above). -/
def Fse.decodeTableStep (maxSymbol : Nat) :
    Nat → Bits.ForwardBits × Int × Nat × List Int →
      DecodeResult
        (ForInStep (Bits.ForwardBits × Int × Nat × List Int)) :=
  fun _ st => do
    let mut r : Bits.ForwardBits := st.1
    let mut remaining : Int := st.2.1
    let mut symb : Nat := st.2.2.1
    let mut freqs : List Int := st.2.2.2
    if remaining > 0 then
      if symb > maxSymbol then
        throw .symbolOutOfRange
      let bits := Fse.highestBit (remaining.toNat + 1) + 1
      let (val, r') ← (r.readBits bits)
      r := r'
      let lowerMask := (1 <<< (bits - 1)) - 1
      let threshold := (1 <<< bits) - 1 - (remaining.toNat + 1)
      let mut val : Nat := val
      if val &&& lowerMask < threshold then
        val := val &&& lowerMask
        r := { r with bitPos := r.bitPos - 1 }
      else if val > lowerMask then
        val := val - threshold
      let proba : Int := val - 1
      freqs := freqs ++ [proba]
      symb := symb + 1
      remaining := remaining - proba.natAbs
      if proba == 0 then
        let (r', symb', freqs', rep) ← forIn
            (List.range (r.totalBits + 1)) (r, symb, freqs, 3)
            Fse.decodeTableFlagsStep
        r := r'
        symb := symb'
        freqs := freqs'
        if rep == 3 then
          throw .impossible
    pure (ForInStep.yield (r, remaining, symb, freqs))

/-- One table-description pass never raises `remaining`: it either
leaves the state alone or subtracts a probability's points. -/
theorem Fse.decodeTableStep_remaining_le (maxSymbol : Nat)
    (a : Nat) (st : Bits.ForwardBits × Int × Nat × List Int)
    (b' : Bits.ForwardBits × Int × Nat × List Int)
    (h : Fse.decodeTableStep maxSymbol a st = .ok (.yield b')) :
    b'.snd.fst ≤ st.snd.fst := by
  unfold Fse.decodeTableStep at h
  dsimp only at h
  split at h
  · split at h
    · cases h
    · rcases bind_ok_cases h with ⟨p, hp, h⟩
      split at h
      · split at h
        · rcases bind_ok_cases h with ⟨stRep, hsubF, h⟩
          split at h
          · cases h
          · cases h
            dsimp only
            omega
        · cases h
          dsimp only
          omega
      · split at h
        · split at h
          · rcases bind_ok_cases h with ⟨stRep, hsubF, h⟩
            split at h
            · cases h
            · cases h
              dsimp only
              omega
          · cases h
            dsimp only
            omega
        · split at h
          · rcases bind_ok_cases h with ⟨stRep, hsubF, h⟩
            split at h
            · cases h
            · cases h
              dsimp only
              omega
          · cases h
            dsimp only
            omega
  · cases h
    dsimp only
    omega

/-- The table-description loop in `Fse.decodeTable` never returns
`impossible`, and a successful run ends with `remaining ≤ 0`: each
pass with `remaining > 0` raises `symb` by at least one and throws
once `symb > maxSymbol`, so `maxSymbol + 2` passes cannot all leave
`remaining > 0`; and the zero-run flag loop cannot end with
`rep = 3`, since each `rep = 3` pass consumes 2 more reader bits
and there are only `totalBits + 1` passes. -/
theorem Fse.decodeTable_loop_ne (r : Bits.ForwardBits)
    (accuracyLog maxSymbol : Nat) (hacc : accuracyLog ≤ 56) :
    (forIn (List.range (maxSymbol + 2)) (r, 2 ^ accuracyLog, 0, [])
        (Fse.decodeTableStep maxSymbol) ≠ .error .impossible) ∧
      ∀ st, forIn (List.range (maxSymbol + 2))
          (r, 2 ^ accuracyLog, 0, []) (Fse.decodeTableStep maxSymbol) =
            .ok st → st.snd.fst ≤ 0 := by
  have hflags : ∀ (y : Nat) (ys : List Nat)
      (rst : Bits.ForwardBits × Nat × List Int × Nat)
      (base : Nat),
      ((rst.1.bitPos + 2 * (y :: ys).length > rst.1.totalBits ∨
          rst.2.2.2 ≠ 3) ∧ rst.1.bitPos ≤ rst.1.totalBits ∧
        rst.2.1 ≥ base) →
      Fse.decodeTableFlagsStep y rst ≠ .error .impossible ∧
        (∀ b', Fse.decodeTableFlagsStep y rst = .ok (.yield b') →
          (b'.1.bitPos + 2 * ys.length > b'.1.totalBits ∨
              b'.2.2.2 ≠ 3) ∧ b'.1.bitPos ≤ b'.1.totalBits ∧
            b'.2.1 ≥ base) ∧
        ∀ b', Fse.decodeTableFlagsStep y rst = .ok (.done b') →
          (b'.1.bitPos + 2 * 0 > b'.1.totalBits ∨
              b'.2.2.2 ≠ 3) ∧ b'.1.bitPos ≤ b'.1.totalBits ∧
            b'.2.1 ≥ base := by
    intro y ys rst base hQ
    rcases hQ with ⟨hQ1, hQval, hQsymb⟩
    refine ⟨?_, ?_, ?_⟩
    · unfold Fse.decodeTableFlagsStep
      dsimp only
      split
      · exact pure_ne_impossible _
      · refine bind_ne_impossible
          (Bits.ForwardBits.readBits_ne _ _) ?_
        intro q
        refine bind_ne_impossible ?_ (fun _ => pure_ne_impossible _)
        exact forIn_ne_impossible (fun _ _ => pure_ne_impossible _) _
    · intro b' hb'
      unfold Fse.decodeTableFlagsStep at hb'
      dsimp only at hb'
      split at hb'
      · cases hb'
      · rename_i hrep
        rcases bind_ok_cases hb' with ⟨q, hq, hb'⟩
        rcases bind_ok_cases hb' with ⟨stZ, hZsub, hb'⟩
        cases hb'
        have hb := Bits.ForwardBits.readBits_ok_bits hq
        have hQz : stZ.1 ≥ rst.2.1 := by
          refine (forIn_preserves_ne
            (P := fun (zs : List Nat) (ast : Nat × List Int) =>
              ast.1 ≥ rst.2.1) ?_ ?_).2 stZ hZsub
          · intro _ _ ast hZ
            refine ⟨pure_ne_impossible _, ?_, ?_⟩
            · intro b'' hb''
              cases hb''
              show ast.1 + 1 ≥ rst.2.1
              omega
            · intro b'' hb''
              cases hb''
          · exact Nat.le_refl _
        have hrep3 : rst.2.2.2 = 3 := by
          by_cases h3 : rst.2.2.2 = 3
          · exact h3
          · exfalso
            apply hrep
            simp [h3]
        refine ⟨?_, ?_, ?_⟩
        · rcases hQ1 with hl | hr
          · left
            show q.2.bitPos + 2 * ys.length > q.2.totalBits
            rw [hb.1, hb.2.1]
            simp only [List.length_cons] at hl
            omega
          · exact (hr hrep3).elim
        · show q.2.bitPos ≤ q.2.totalBits
          exact hb.2.2
        · show stZ.1 ≥ base
          omega
    · intro b' hb'
      unfold Fse.decodeTableFlagsStep at hb'
      dsimp only at hb'
      split at hb'
      · rename_i hrep
        cases hb'
        refine ⟨Or.inr ?_, hQval, hQsymb⟩
        intro h3
        rw [h3] at hrep
        simp at hrep
      · rcases bind_ok_cases hb' with ⟨q, hq, hb'⟩
        rcases bind_ok_cases hb' with ⟨stZ, hZsub, hb'⟩
        cases hb'
  have hstep : ∀ (a : Nat) (as : List Nat)
      (st : Bits.ForwardBits × Int × Nat × List Int),
      (st.snd.fst ≤ 0 ∨ ((a :: as) ≠ [] ∧
          st.snd.snd.fst + (a :: as).length ≥ maxSymbol + 2)) ∧
        st.snd.fst ≤ ((2 ^ accuracyLog : Nat) : Int) →
      Fse.decodeTableStep maxSymbol a st ≠ .error .impossible ∧
        (∀ b', Fse.decodeTableStep maxSymbol a st = .ok (.yield b') →
          (b'.snd.fst ≤ 0 ∨ (as ≠ [] ∧
            b'.snd.snd.fst + as.length ≥ maxSymbol + 2)) ∧
            b'.snd.fst ≤ ((2 ^ accuracyLog : Nat) : Int)) ∧
        ∀ b', Fse.decodeTableStep maxSymbol a st = .ok (.done b') →
          (b'.snd.fst ≤ 0 ∨ (([] : List Nat) ≠ [] ∧
            b'.snd.snd.fst + List.length ([] : List Nat) ≥
              maxSymbol + 2)) ∧
            b'.snd.fst ≤ ((2 ^ accuracyLog : Nat) : Int) := by
    intro a as st hP
    obtain ⟨hP, hrem⟩ := hP
    refine ⟨?_, ?_, ?_⟩
    · unfold Fse.decodeTableStep
      dsimp only
      split
      · split
        · throw_leaf
        · intro hEq
          rcases bind_error_impossible_cases hEq with
            hsub | ⟨p, hp, hEq⟩
          · exact Bits.ForwardBits.readBits_ne _ _ hsub
          · split at hEq
            · split at hEq
              · rcases bind_error_impossible_cases hEq with
                  hsubF | ⟨stRep, hsubF, hEq⟩
                · refine (forIn_preserves_ne
                    (P := fun (ys : List Nat)
                        (rst : Bits.ForwardBits × Nat × List Int ×
                          Nat) =>
                      (rst.1.bitPos + 2 * ys.length >
                          rst.1.totalBits ∨
                          rst.2.2.2 ≠ 3) ∧
                        rst.1.bitPos ≤ rst.1.totalBits ∧
                        rst.2.1 ≥ st.snd.snd.fst + 1)
                    (fun y ys rst =>
                      hflags y ys rst (st.snd.snd.fst + 1)) ?_).1
                    hsubF
                  refine ⟨Or.inl ?_, ?_, ?_⟩
                  · show p.2.bitPos - 1 +
                        2 * (List.range (p.2.totalBits + 1)).length >
                      p.2.totalBits
                    simp only [List.length_range]
                    omega
                  · show p.2.bitPos - 1 ≤ p.2.totalBits
                    have hv :=
                      (Bits.ForwardBits.readBits_ok_bits hp).2.2
                    omega
                  · exact Nat.le_refl _
                · have hQfin :
                      (stRep.1.bitPos + 2 * 0 > stRep.1.totalBits ∨
                          stRep.2.2.2 ≠ 3) ∧
                        stRep.1.bitPos ≤ stRep.1.totalBits ∧
                        stRep.2.1 ≥ st.snd.snd.fst + 1 := by
                    refine (forIn_preserves_ne
                      (P := fun (ys : List Nat)
                          (rst : Bits.ForwardBits × Nat × List Int ×
                            Nat) =>
                        (rst.1.bitPos + 2 * ys.length >
                            rst.1.totalBits ∨
                            rst.2.2.2 ≠ 3) ∧
                          rst.1.bitPos ≤ rst.1.totalBits ∧
                          rst.2.1 ≥ st.snd.snd.fst + 1)
                      (fun y ys rst =>
                        hflags y ys rst (st.snd.snd.fst + 1)) ?_).2
                      stRep hsubF
                    refine ⟨Or.inl ?_, ?_, ?_⟩
                    · show p.2.bitPos - 1 +
                          2 * (List.range (p.2.totalBits + 1)).length >
                        p.2.totalBits
                      simp only [List.length_range]
                      omega
                    · show p.2.bitPos - 1 ≤ p.2.totalBits
                      have hv :=
                        (Bits.ForwardBits.readBits_ok_bits hp).2.2
                      omega
                    · exact Nat.le_refl _
                  rcases hQfin with ⟨hQ1, hQval, -⟩
                  split at hEq
                  · have hrep3 : stRep.2.2.2 ≠ 3 := by
                      rcases hQ1 with hl | hr
                      · exfalso
                        omega
                      · exact hr
                    exact hrep3 (Nat.eq_of_beq_eq_true (by assumption))
                  · cases hEq
              · cases hEq
            · split at hEq
              · split at hEq
                · rcases bind_error_impossible_cases hEq with
                    hsubF | ⟨stRep, hsubF, hEq⟩
                  · refine (forIn_preserves_ne
                      (P := fun (ys : List Nat)
                          (rst : Bits.ForwardBits × Nat × List Int ×
                            Nat) =>
                        (rst.1.bitPos + 2 * ys.length >
                            rst.1.totalBits ∨
                            rst.2.2.2 ≠ 3) ∧
                          rst.1.bitPos ≤ rst.1.totalBits ∧
                          rst.2.1 ≥ st.snd.snd.fst + 1)
                      (fun y ys rst =>
                        hflags y ys rst (st.snd.snd.fst + 1)) ?_).1
                      hsubF
                    refine ⟨Or.inl ?_, ?_, ?_⟩
                    · simp only [List.length_range]
                      omega
                    · exact (Bits.ForwardBits.readBits_ok_bits hp).2.2
                    · exact Nat.le_refl _
                  · have hQfin :
                        (stRep.1.bitPos + 2 * 0 > stRep.1.totalBits ∨
                            stRep.2.2.2 ≠ 3) ∧
                          stRep.1.bitPos ≤ stRep.1.totalBits ∧
                          stRep.2.1 ≥ st.snd.snd.fst + 1 := by
                      refine (forIn_preserves_ne
                        (P := fun (ys : List Nat)
                            (rst : Bits.ForwardBits × Nat × List Int ×
                              Nat) =>
                          (rst.1.bitPos + 2 * ys.length >
                              rst.1.totalBits ∨
                              rst.2.2.2 ≠ 3) ∧
                            rst.1.bitPos ≤ rst.1.totalBits ∧
                            rst.2.1 ≥ st.snd.snd.fst + 1)
                        (fun y ys rst =>
                          hflags y ys rst (st.snd.snd.fst + 1)) ?_).2
                        stRep hsubF
                      refine ⟨Or.inl ?_, ?_, ?_⟩
                      · simp only [List.length_range]
                        omega
                      · exact (Bits.ForwardBits.readBits_ok_bits hp).2.2
                      · exact Nat.le_refl _
                    rcases hQfin with ⟨hQ1, hQval, -⟩
                    split at hEq
                    · have hrep3 : stRep.2.2.2 ≠ 3 := by
                        rcases hQ1 with hl | hr
                        · exfalso
                          omega
                        · exact hr
                      exact hrep3 (Nat.eq_of_beq_eq_true (by assumption))
                    · cases hEq
                · cases hEq
              · split at hEq
                · rcases bind_error_impossible_cases hEq with
                    hsubF | ⟨stRep, hsubF, hEq⟩
                  · refine (forIn_preserves_ne
                      (P := fun (ys : List Nat)
                          (rst : Bits.ForwardBits × Nat × List Int ×
                            Nat) =>
                        (rst.1.bitPos + 2 * ys.length >
                            rst.1.totalBits ∨
                            rst.2.2.2 ≠ 3) ∧
                          rst.1.bitPos ≤ rst.1.totalBits ∧
                          rst.2.1 ≥ st.snd.snd.fst + 1)
                      (fun y ys rst =>
                        hflags y ys rst (st.snd.snd.fst + 1)) ?_).1
                      hsubF
                    refine ⟨Or.inl ?_, ?_, ?_⟩
                    · simp only [List.length_range]
                      omega
                    · exact (Bits.ForwardBits.readBits_ok_bits hp).2.2
                    · exact Nat.le_refl _
                  · have hQfin :
                        (stRep.1.bitPos + 2 * 0 > stRep.1.totalBits ∨
                            stRep.2.2.2 ≠ 3) ∧
                          stRep.1.bitPos ≤ stRep.1.totalBits ∧
                          stRep.2.1 ≥ st.snd.snd.fst + 1 := by
                      refine (forIn_preserves_ne
                        (P := fun (ys : List Nat)
                            (rst : Bits.ForwardBits × Nat × List Int ×
                              Nat) =>
                          (rst.1.bitPos + 2 * ys.length >
                              rst.1.totalBits ∨
                              rst.2.2.2 ≠ 3) ∧
                            rst.1.bitPos ≤ rst.1.totalBits ∧
                            rst.2.1 ≥ st.snd.snd.fst + 1)
                        (fun y ys rst =>
                          hflags y ys rst (st.snd.snd.fst + 1)) ?_).2
                        stRep hsubF
                      refine ⟨Or.inl ?_, ?_, ?_⟩
                      · simp only [List.length_range]
                        omega
                      · exact (Bits.ForwardBits.readBits_ok_bits hp).2.2
                      · exact Nat.le_refl _
                    rcases hQfin with ⟨hQ1, hQval, -⟩
                    split at hEq
                    · have hrep3 : stRep.2.2.2 ≠ 3 := by
                        rcases hQ1 with hl | hr
                        · exfalso
                          omega
                        · exact hr
                      exact hrep3 (Nat.eq_of_beq_eq_true (by assumption))
                    · cases hEq
                · cases hEq
      · exact pure_ne_impossible _
    · intro b' hb'
      have hbnd : b'.snd.fst ≤ ((2 ^ accuracyLog : Nat) : Int) := by
        have hle := Fse.decodeTableStep_remaining_le maxSymbol a st
          b' hb'
        omega
      refine ⟨?_, hbnd⟩
      unfold Fse.decodeTableStep at hb'
      dsimp only at hb'
      split at hb'
      · split at hb'
        · cases hb'
        · rcases bind_ok_cases hb' with ⟨p, hp, hb'⟩
          split at hb'
          · split at hb'
            · rcases bind_ok_cases hb' with ⟨stRep, hsubF, hb'⟩
              have hQfin :
                  (stRep.1.bitPos + 2 * 0 > stRep.1.totalBits ∨
                      stRep.2.2.2 ≠ 3) ∧
                    stRep.1.bitPos ≤ stRep.1.totalBits ∧
                    stRep.2.1 ≥ st.snd.snd.fst + 1 := by
                refine (forIn_preserves_ne
                  (P := fun (ys : List Nat)
                      (rst : Bits.ForwardBits × Nat × List Int ×
                        Nat) =>
                    (rst.1.bitPos + 2 * ys.length > rst.1.totalBits ∨
                        rst.2.2.2 ≠ 3) ∧
                      rst.1.bitPos ≤ rst.1.totalBits ∧
                      rst.2.1 ≥ st.snd.snd.fst + 1)
                  (fun y ys rst =>
                    hflags y ys rst (st.snd.snd.fst + 1)) ?_).2
                  stRep hsubF
                refine ⟨Or.inl ?_, ?_, ?_⟩
                · show p.2.bitPos - 1 +
                      2 * (List.range (p.2.totalBits + 1)).length >
                    p.2.totalBits
                  simp only [List.length_range]
                  omega
                · show p.2.bitPos - 1 ≤ p.2.totalBits
                  have hv :=
                    (Bits.ForwardBits.readBits_ok_bits hp).2.2
                  omega
                · exact Nat.le_refl _
              rcases hQfin with ⟨hQ1, hQval, hQsymb⟩
              split at hb'
              · cases hb'
              · cases hb'
                rcases hP with hPle | ⟨-, hge⟩
                · exfalso
                  omega
                · simp only [List.length_cons] at hge
                  by_cases has : as = []
                  · exfalso
                    subst has
                    simp only [List.length_cons, List.length_nil] at hge
                    omega
                  · refine Or.inr ⟨has, ?_⟩
                    show stRep.2.1 + as.length ≥ maxSymbol + 2
                    omega
            · cases hb'
              rcases hP with hPle | ⟨-, hge⟩
              · exfalso
                omega
              · simp only [List.length_cons] at hge
                by_cases has : as = []
                · exfalso
                  subst has
                  simp only [List.length_cons, List.length_nil] at hge
                  omega
                · refine Or.inr ⟨has, ?_⟩
                  show st.snd.snd.fst + 1 + as.length ≥ maxSymbol + 2
                  omega
          · split at hb'
            · split at hb'
              · rcases bind_ok_cases hb' with ⟨stRep, hsubF, hb'⟩
                have hQfin :
                    (stRep.1.bitPos + 2 * 0 > stRep.1.totalBits ∨
                        stRep.2.2.2 ≠ 3) ∧
                      stRep.1.bitPos ≤ stRep.1.totalBits ∧
                      stRep.2.1 ≥ st.snd.snd.fst + 1 := by
                  refine (forIn_preserves_ne
                    (P := fun (ys : List Nat)
                        (rst : Bits.ForwardBits × Nat × List Int ×
                          Nat) =>
                      (rst.1.bitPos + 2 * ys.length > rst.1.totalBits ∨
                          rst.2.2.2 ≠ 3) ∧
                        rst.1.bitPos ≤ rst.1.totalBits ∧
                        rst.2.1 ≥ st.snd.snd.fst + 1)
                    (fun y ys rst =>
                      hflags y ys rst (st.snd.snd.fst + 1)) ?_).2
                    stRep hsubF
                  refine ⟨Or.inl ?_, ?_, ?_⟩
                  · simp only [List.length_range]
                    omega
                  · exact (Bits.ForwardBits.readBits_ok_bits hp).2.2
                  · exact Nat.le_refl _
                rcases hQfin with ⟨hQ1, hQval, hQsymb⟩
                split at hb'
                · cases hb'
                · cases hb'
                  rcases hP with hPle | ⟨-, hge⟩
                  · exfalso
                    omega
                  · simp only [List.length_cons] at hge
                    by_cases has : as = []
                    · exfalso
                      subst has
                      simp only [List.length_cons, List.length_nil] at hge
                      omega
                    · refine Or.inr ⟨has, ?_⟩
                      show stRep.2.1 + as.length ≥ maxSymbol + 2
                      omega
              · cases hb'
                rcases hP with hPle | ⟨-, hge⟩
                · exfalso
                  omega
                · simp only [List.length_cons] at hge
                  by_cases has : as = []
                  · exfalso
                    subst has
                    simp only [List.length_cons, List.length_nil] at hge
                    omega
                  · refine Or.inr ⟨has, ?_⟩
                    show st.snd.snd.fst + 1 + as.length ≥ maxSymbol + 2
                    omega
            · split at hb'
              · rcases bind_ok_cases hb' with ⟨stRep, hsubF, hb'⟩
                have hQfin :
                    (stRep.1.bitPos + 2 * 0 > stRep.1.totalBits ∨
                        stRep.2.2.2 ≠ 3) ∧
                      stRep.1.bitPos ≤ stRep.1.totalBits ∧
                      stRep.2.1 ≥ st.snd.snd.fst + 1 := by
                  refine (forIn_preserves_ne
                    (P := fun (ys : List Nat)
                        (rst : Bits.ForwardBits × Nat × List Int ×
                          Nat) =>
                      (rst.1.bitPos + 2 * ys.length > rst.1.totalBits ∨
                          rst.2.2.2 ≠ 3) ∧
                        rst.1.bitPos ≤ rst.1.totalBits ∧
                        rst.2.1 ≥ st.snd.snd.fst + 1)
                    (fun y ys rst =>
                      hflags y ys rst (st.snd.snd.fst + 1)) ?_).2
                    stRep hsubF
                  refine ⟨Or.inl ?_, ?_, ?_⟩
                  · simp only [List.length_range]
                    omega
                  · exact (Bits.ForwardBits.readBits_ok_bits hp).2.2
                  · exact Nat.le_refl _
                rcases hQfin with ⟨hQ1, hQval, hQsymb⟩
                split at hb'
                · cases hb'
                · cases hb'
                  rcases hP with hPle | ⟨-, hge⟩
                  · exfalso
                    omega
                  · simp only [List.length_cons] at hge
                    by_cases has : as = []
                    · exfalso
                      subst has
                      simp only [List.length_cons, List.length_nil] at hge
                      omega
                    · refine Or.inr ⟨has, ?_⟩
                      show stRep.2.1 + as.length ≥ maxSymbol + 2
                      omega
              · cases hb'
                rcases hP with hPle | ⟨-, hge⟩
                · exfalso
                  omega
                · simp only [List.length_cons] at hge
                  by_cases has : as = []
                  · exfalso
                    subst has
                    simp only [List.length_cons, List.length_nil] at hge
                    omega
                  · refine Or.inr ⟨has, ?_⟩
                    show st.snd.snd.fst + 1 + as.length ≥ maxSymbol + 2
                    omega
      · cases hb'
        exact Or.inl (by show st.snd.fst ≤ 0; omega)
    · intro b' hb'
      unfold Fse.decodeTableStep at hb'
      dsimp only at hb'
      split at hb'
      · split at hb'
        · cases hb'
        · rcases bind_ok_cases hb' with ⟨p, hp, hb'⟩
          split at hb'
          · split at hb'
            · rcases bind_ok_cases hb' with ⟨stRep, hsubF, hb'⟩
              split at hb'
              · cases hb'
              · cases hb'
            · cases hb'
          · split at hb'
            · split at hb'
              · rcases bind_ok_cases hb' with ⟨stRep, hsubF, hb'⟩
                split at hb'
                · cases hb'
                · cases hb'
              · cases hb'
            · split at hb'
              · rcases bind_ok_cases hb' with ⟨stRep, hsubF, hb'⟩
                split at hb'
                · cases hb'
                · cases hb'
              · cases hb'
      · cases hb'
  have hinit : (fun (xs : List Nat)
        (st : Bits.ForwardBits × Int × Nat × List Int) =>
      (st.snd.fst ≤ 0 ∨ (xs ≠ [] ∧
        st.snd.snd.fst + xs.length ≥ maxSymbol + 2)) ∧
        st.snd.fst ≤ ((2 ^ accuracyLog : Nat) : Int))
      (List.range (maxSymbol + 2)) (r, 2 ^ accuracyLog, 0, []) := by
    refine ⟨Or.inr ⟨?_, ?_⟩, ?_⟩
    · intro h
      have hl := congrArg List.length h
      simp [List.length_range] at hl
    · simp only [List.length_range]
      omega
    · dsimp only
      simp
  have hloop := forIn_preserves_ne
    (P := fun (xs : List Nat)
        (st : Bits.ForwardBits × Int × Nat × List Int) =>
      (st.snd.fst ≤ 0 ∨ (xs ≠ [] ∧
        st.snd.snd.fst + xs.length ≥ maxSymbol + 2)) ∧
        st.snd.fst ≤ ((2 ^ accuracyLog : Nat) : Int)) hstep hinit
  refine ⟨hloop.1, fun st hsub => ?_⟩
  have hA := hloop.2 st hsub
  rcases hA with ⟨hle | ⟨hne, -⟩, -⟩
  · exact hle
  · exact (hne rfl).elim

theorem Fse.decodeTable_ne (r : Bits.ForwardBits)
    (maxAccuracyLog maxSymbol : Nat) :
    Fse.decodeTable r maxAccuracyLog maxSymbol ≠
      .error .impossible := by
  intro h
  simp only [Fse.decodeTable] at h
  simp only [Std.Legacy.Range.forIn_eq_forIn_range'] at h
  dsimp only [Std.Legacy.Range.size] at h
  simp only [Nat.sub_zero, Nat.add_sub_cancel, Nat.div_one,
    ← List.range_eq_range'] at h
  rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
  · exact Bits.ForwardBits.readBits_ne r 4 hsub
  · obtain ⟨low4, r⟩ := p
    have hlow : low4 < 16 := Bits.ForwardBits.readBits_ok_lt hsub
    by_cases hlog : low4 + 5 > maxAccuracyLog
    · simp [hlog, throw_eq_error, Bind.bind, Except.bind] at h
    · rw [ite_eq_right hlog] at h
      rcases bind_error_impossible_cases h with hsub | ⟨st, hsub, h⟩
      · exact (Fse.decodeTable_loop_ne r (low4 + 5) maxSymbol
          (by omega)).1 hsub
      · by_cases hrem : st.snd.fst > 0
        · have hle :=
            (Fse.decodeTable_loop_ne r (low4 + 5) maxSymbol
              (by omega)).2 st hsub
          omega
        · rw [ite_eq_right hrem] at h
          rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
          · exact Fse.buildTable_ne _ _ hsub
          · cases h

/-- Appending one frequency keeps the nonzero-index bound: the
new index is the old length, which is the symbol counter. -/
theorem freqs_append_bound {freqs : List Int} {proba : Int}
    {maxSymbol symb : Nat} (hlen : freqs.length = symb)
    (hsymb : symb ≤ maxSymbol)
    (hb : ∀ i f, freqs[i]? = some f → f ≠ 0 → i ≤ maxSymbol) :
    ∀ i f, (freqs ++ [proba])[i]? = some f → f ≠ 0 →
      i ≤ maxSymbol := by
  intro i f hi hf
  have hib : i < (freqs ++ [proba]).length :=
    (List.getElem?_eq_some_iff.mp hi).1
  rw [List.getElem?_append] at hi
  by_cases hlt : i < freqs.length
  · rw [if_pos hlt] at hi
    exact hb i f hi hf
  · rw [if_neg hlt] at hi
    simp only [List.length_append, List.length_singleton] at hib
    omega

/-- A zero-run flag loop run preserves the frequency facts: it
only appends zeros, one per counted symbol. -/
theorem Fse.decodeTableFlags_ok_freqs (maxSymbol : Nat)
    {rst rst' : Bits.ForwardBits × Nat × List Int × Nat}
    (hfor : forIn (List.range (rst.1.totalBits + 1)) rst
        Fse.decodeTableFlagsStep = .ok rst')
    (hlen : rst.2.2.1.length = rst.2.1)
    (hb : ∀ i f, rst.2.2.1[i]? = some f → f ≠ 0 → i ≤ maxSymbol) :
    rst'.2.2.1.length = rst'.2.1 ∧
      ∀ i f, rst'.2.2.1[i]? = some f → f ≠ 0 → i ≤ maxSymbol := by
  refine (forIn_preserves_ne
    (P := fun (xs : List Nat)
        (rst : Bits.ForwardBits × Nat × List Int × Nat) =>
      rst.2.2.1.length = rst.2.1 ∧
        ∀ i f, rst.2.2.1[i]? = some f → f ≠ 0 → i ≤ maxSymbol)
    (by
      intro y ys rst hQ
      obtain ⟨hlenQ, hbQ⟩ := hQ
      refine ⟨?_, ?_, ?_⟩
      · unfold Fse.decodeTableFlagsStep
        dsimp only
        split
        · exact pure_ne_impossible _
        · refine bind_ne_impossible
            (Bits.ForwardBits.readBits_ne _ _) ?_
          intro q
          exact bind_ne_impossible
            (forIn_ne_impossible (by
              intro _ _
              exact pure_ne_impossible _) _)
            (fun _ => pure_ne_impossible _)
      · intro b' hb'
        unfold Fse.decodeTableFlagsStep at hb'
        dsimp only at hb'
        split at hb'
        · cases hb'
        · rcases bind_ok_cases hb' with ⟨q, hrb, hb'⟩
          have hinner : ∀ (s' : Nat × List Int),
              forIn (List.range q.1) (rst.2.1, rst.2.2.1)
                  (fun _ (s : Nat × List Int) =>
                    (pure (ForInStep.yield (s.1 + 1, s.2 ++ [0])) :
                      DecodeResult (ForInStep (Nat × List Int)))) =
                  Except.ok s' →
                s'.2.length = s'.1 ∧
                  ∀ i f, s'.2[i]? = some f → f ≠ 0 →
                    i ≤ maxSymbol := by
            intro s' hs'
            refine (forIn_preserves_ne
              (P := fun (xs : List Nat) (s : Nat × List Int) =>
                s.2.length = s.1 ∧
                  ∀ i f, s.2[i]? = some f → f ≠ 0 →
                    i ≤ maxSymbol)
              (by
                intro _ _ s hS
                obtain ⟨hlenS, hbS⟩ := hS
                refine ⟨pure_ne_impossible _, ?_, ?_⟩
                · intro b'' hb''
                  cases hb''
                  refine ⟨by
                    simp only [List.length_append,
                      List.length_singleton]
                    omega, ?_⟩
                  intro i f hi hf
                  rw [List.getElem?_append] at hi
                  by_cases hlt : i < s.2.length
                  · rw [if_pos hlt] at hi
                    exact hbS i f hi hf
                  · rw [if_neg hlt] at hi
                    have hib : i < (s.2 ++ [(0 : Int)]).length :=
                      (List.getElem?_eq_some_iff.mp
                        (by
                          have h2 : (s.2 ++ [(0 : Int)])[i]? =
                              some f := by
                            rw [List.getElem?_append, if_neg hlt]
                            exact hi
                          exact h2)).1
                    simp only [List.length_append,
                      List.length_singleton] at hib
                    have hsub : i - s.2.length = 0 := by omega
                    rw [hsub] at hi
                    simp at hi
                    exact (hf hi.symm).elim
                · intro b'' hb''
                  cases hb'')
              ⟨hlenQ, hbQ⟩).2 s' hs'
          rcases bind_ok_cases hb' with ⟨s', hs', hb'⟩
          cases hb'
          exact hinner s' hs'
      · intro b' hb'
        unfold Fse.decodeTableFlagsStep at hb'
        dsimp only at hb'
        split at hb'
        · cases hb'
          exact ⟨hlenQ, hbQ⟩
        · rcases bind_ok_cases hb' with ⟨q, hrb, hb'⟩
          rcases bind_ok_cases hb' with ⟨s', hs', hb'⟩
          cases hb')
    ⟨hlen, hb⟩).2 rst' hfor


set_option maxHeartbeats 3200000 in
/-- Component-wise form of `Fse.decodeTableFlags_ok_freqs`, so
call sites unify the loop state syntactically. -/
theorem Fse.decodeTableFlags_ok_freqs' (maxSymbol : Nat)
    (r : Bits.ForwardBits) (symb : Nat) (freqs : List Int)
    (stRep : Bits.ForwardBits × Nat × List Int × Nat)
    (hfor : forIn (List.range (r.totalBits + 1)) (r, symb, freqs, 3)
        Fse.decodeTableFlagsStep = .ok stRep)
    (hlen : freqs.length = symb)
    (hb : ∀ i f, freqs[i]? = some f → f ≠ 0 → i ≤ maxSymbol) :
    stRep.2.2.1.length = stRep.2.1 ∧
      ∀ i f, stRep.2.2.1[i]? = some f → f ≠ 0 → i ≤ maxSymbol :=
  Fse.decodeTableFlags_ok_freqs (rst := (r, symb, freqs, 3))
    (rst' := stRep) maxSymbol hfor hlen hb

set_option maxHeartbeats 3200000 in
/-- One table-description pass yields a state whose frequencies
still sit at symbol indices: a new nonzero frequency lands at the
symbol counter, which the pass checked against `maxSymbol`, and
the zero-run loop only appends zeros. -/
theorem Fse.decodeTableStep_ok_freqs (maxSymbol : Nat) (a : Nat)
    (st : Bits.ForwardBits × Int × Nat × List Int)
    (hlen : st.2.2.2.length = st.2.2.1)
    (hb : ∀ i f, st.2.2.2[i]? = some f → f ≠ 0 → i ≤ maxSymbol)
    {out : ForInStep (Bits.ForwardBits × Int × Nat × List Int)}
    (h : Fse.decodeTableStep maxSymbol a st = .ok out) :
    ∃ b', out = .yield b' ∧ b'.2.2.2.length = b'.2.2.1 ∧
      ∀ i f, b'.2.2.2[i]? = some f → f ≠ 0 → i ≤ maxSymbol := by
  unfold Fse.decodeTableStep at h
  dsimp only at h
  split at h
  · split at h
    · cases h
    · rcases bind_ok_cases h with ⟨p, hp, h⟩
      have hle : st.2.2.1 ≤ maxSymbol :=
        Nat.le_of_not_gt (by assumption)
      have hbound : ∀ (x : Int) i f, (st.2.2.2 ++ [x])[i]? = some f → f ≠ 0 → i ≤ maxSymbol := by
        intro x i f hi hf
        exact freqs_append_bound hlen hle hb i f hi hf
      split at h
      · split at h
        · rcases bind_ok_cases h with ⟨stRep, hsubF, h⟩
          split at h
          · cases h
          · cases h
            obtain ⟨hfl, hfb⟩ :=
              Fse.decodeTableFlags_ok_freqs' maxSymbol _ _ _ _ hsubF
                (by simp [List.length_append, hlen])
                (hbound _)
            exact ⟨_, rfl, hfl, hfb⟩
        · cases h
          exact ⟨_, rfl, by simp [List.length_append, hlen],
              hbound _⟩
      · split at h
        · split at h
          · rcases bind_ok_cases h with ⟨stRep, hsubF, h⟩
            split at h
            · cases h
            · cases h
              obtain ⟨hfl, hfb⟩ :=
                Fse.decodeTableFlags_ok_freqs' maxSymbol _ _ _ _ hsubF
                  (by simp [List.length_append, hlen])
                  (hbound _)
              exact ⟨_, rfl, hfl, hfb⟩
          · cases h
            exact ⟨_, rfl, by simp [List.length_append, hlen],
                hbound _⟩
        · split at h
          · rcases bind_ok_cases h with ⟨stRep, hsubF, h⟩
            split at h
            · cases h
            · cases h
              obtain ⟨hfl, hfb⟩ :=
                Fse.decodeTableFlags_ok_freqs' maxSymbol _ _ _ _ hsubF
                  (by simp [List.length_append, hlen])
                  (hbound _)
              exact ⟨_, rfl, hfl, hfb⟩
          · cases h
            exact ⟨_, rfl, by simp [List.length_append, hlen],
                hbound _⟩
  · cases h
    exact ⟨_, rfl, hlen, hb⟩

/-- A table read by `decodeTable` is a full well-formed table
whose entry symbols are at most `maxSymbol`: the description
loop only records nonzero frequencies at checked symbol indices,
and `buildTable` only emits those symbols. -/
theorem Fse.decodeTable_ok (r : Bits.ForwardBits)
    (maxAccuracyLog maxSymbol : Nat) (hmax : maxAccuracyLog ≤ 57)
    {table : Fse.Table} {r' : Bits.ForwardBits}
    (h : Fse.decodeTable r maxAccuracyLog maxSymbol =
      .ok (table, r')) :
    ∃ (log : Nat) (entries : Array Fse.Entry),
      table = .normal log entries ∧ log ≤ 57 ∧
        entries.size = 2 ^ log ∧
        ∀ i (hi : i < entries.size),
          entries[i].numBits ≤ log ∧
            entries[i].baseline + (2 ^ entries[i].numBits - 1) <
              entries.size ∧
            entries[i].symbol ≤ maxSymbol := by
  simp only [Fse.decodeTable] at h
  simp only [Std.Legacy.Range.forIn_eq_forIn_range'] at h
  dsimp only [Std.Legacy.Range.size] at h
  simp only [Nat.sub_zero, Nat.add_sub_cancel, Nat.div_one,
    ← List.range_eq_range'] at h
  rcases bind_ok_cases h with ⟨p, hsub, h⟩
  obtain ⟨low4, r₁⟩ := p
  have hlow : low4 < 16 := Bits.ForwardBits.readBits_ok_lt hsub
  by_cases hlog : low4 + 5 > maxAccuracyLog
  · rw [ite_eq_left hlog] at h
    simp [throw_eq_error, Bind.bind, Except.bind] at h
  · rw [ite_eq_right hlog] at h
    rcases bind_ok_cases h with ⟨st, hloop, h⟩
    have hfreqs : st.2.2.2.length = st.2.2.1 ∧
        ∀ i f, st.2.2.2[i]? = some f → f ≠ 0 → i ≤ maxSymbol := by
      refine forIn_ok_invariant
        (P := fun (xs : List Nat)
            (st : Bits.ForwardBits × Int × Nat × List Int) =>
          st.2.2.2.length = st.2.2.1 ∧
            ∀ i f, st.2.2.2[i]? = some f → f ≠ 0 →
              i ≤ maxSymbol)
        (by
          intro a as st hP out hout
          obtain ⟨hlen, hb⟩ := hP
          obtain ⟨b', hout', hlen', hb'⟩ :=
            Fse.decodeTableStep_ok_freqs maxSymbol a st hlen hb hout
          exact ⟨b', hout', hlen', hb'⟩)
        (by
          refine ⟨rfl, ?_⟩
          intro i f hi
          simp at hi) hloop
    by_cases hrem : st.snd.fst > 0
    · rw [ite_eq_left hrem] at h
      simp [throw_eq_error, Bind.bind, Except.bind] at h
    · rw [ite_eq_right hrem] at h
      rcases bind_ok_cases h with ⟨table', hbuild, h⟩
      cases h
      obtain ⟨entries, htab, hsize, hentries⟩ :=
        Fse.buildTable_ok _ _ _ hbuild
      refine ⟨low4 + 5, entries, htab, by omega, hsize, ?_⟩
      intro i hi
      obtain ⟨-, hf, hnb, hbase⟩ := hentries i hi
      obtain ⟨f, hfmem, hfne⟩ := hf
      have hget : st.2.2.2[entries[i].symbol]? = some f :=
        zipIdx_fst_getElem? _ _ _ hfmem
      exact ⟨hnb, hbase, hfreqs.2 _ _ hget hfne⟩

/-- A predefined distribution really builds: its accuracy log is
nonzero, so the `predefinedTable` fallback did not fire. -/
theorem Fse.buildTable_predefined_ok (freqs : List Int)
    (accuracyLog : Nat) (hne : accuracyLog ≠ 0)
    (hlog : (Fse.predefinedTable freqs accuracyLog).accuracyLog =
      accuracyLog) :
    Fse.buildTable freqs accuracyLog =
      .ok (Fse.predefinedTable freqs accuracyLog) := by
  cases h : Fse.buildTable freqs accuracyLog with
  | ok t =>
    have h1 : Fse.predefinedTable freqs accuracyLog = t := by
      simp [Fse.predefinedTable, h]
    rw [h1]
  | error e =>
    exfalso
    have h1 : Fse.predefinedTable freqs accuracyLog = .rle 0 := by
      simp [Fse.predefinedTable, h]
    rw [h1] at hlog
    exact hne hlog.symm

theorem Fse.Table.initState_ne (table : Fse.Table)
    (hwf : table.WellFormed) (r : Bits.BackwardBits) :
    Fse.Table.initState table r ≠ .error .impossible := by
  unfold Fse.Table.initState
  cases table with
  | rle symbol => exact pure_ne_impossible _
  | normal accuracyLog entries =>
    exact Bits.BackwardBits.readValue_ne _ _

/-- An initial state read from a well-formed table is in range:
it is an `accuracyLog`-bit value and the table has
`2 ^ accuracyLog` entries. -/
theorem Fse.Table.initState_ok_inRange (table : Fse.Table)
    (hwf : table.WellFormed) (r : Bits.BackwardBits)
    {state : Nat} {r' : Bits.BackwardBits}
    (h : Fse.Table.initState table r = .ok (state, r')) :
    Fse.Table.StateInRange table state := by
  cases table with
  | rle symbol => trivial
  | normal accuracyLog entries =>
    have h' : r.readValue accuracyLog = .ok (state, r') := h
    have hlt : state < 2 ^ accuracyLog :=
      Bits.BackwardBits.readValue_ok_lt r accuracyLog h'
    have hsize : entries.size = 2 ^ accuracyLog := hwf.2.1
    show state < entries.size
    omega

theorem Fse.Table.decodeInterleaved2_ne (table : Fse.Table)
    (hwf : table.WellFormed) (r : Bits.BackwardBits)
    (maxSymbols : Nat) :
    Fse.Table.decodeInterleaved2 table r maxSymbols ≠
      .error .impossible := by
  intro h
  simp only [Fse.Table.decodeInterleaved2] at h
  simp only [Std.Legacy.Range.forIn_eq_forIn_range'] at h
  dsimp only [Std.Legacy.Range.size] at h
  simp only [Nat.sub_zero, Nat.add_sub_cancel, Nat.div_one,
    ← List.range_eq_range'] at h
  rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
  · exact Fse.Table.initState_ne table hwf r hsub
  · obtain ⟨state1, r₁⟩ := p
    have hr1 : Fse.Table.StateInRange table state1 :=
      Fse.Table.initState_ok_inRange table hwf r hsub
    rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
    · exact Fse.Table.initState_ne table hwf r₁ hsub
    · obtain ⟨state2, r₂⟩ := p
      have hr2 : Fse.Table.StateInRange table state2 :=
        Fse.Table.initState_ok_inRange table hwf r₁ hsub
      have hloop := forIn_preserves_ne
        (init := (none, state1, state2, r₂, []))
        (xs := List.range (maxSymbols + 2))
        (P := fun (xs : List Nat)
            (st : Option (List UInt8) × Nat × Nat ×
              Bits.BackwardBits × List UInt8) =>
          (xs = [] ∨ st.fst = none) ∧
            (st.fst ≠ none ∨
              (st.2.2.2.2.length + 2 * xs.length ≥
                  2 * (maxSymbols + 2) ∧
                st.2.2.2.2.length ≤ maxSymbols + 1)) ∧
            Fse.Table.StateInRange table st.2.1 ∧
            Fse.Table.StateInRange table st.2.2.1)
        (step := fun _ st =>
          if st.2.2.2.2.length ≥ maxSymbols then
            throw DecodeError.tooManySymbols
          else
            table.entry st.2.1 >>= fun entry1 =>
            st.2.2.2.1.readValuePad entry1.numBits >>= fun x1 =>
            (if entry1.numBits > st.2.2.2.1.remaining then
              if (st.2.2.2.2 ++ [entry1.symbol.toUInt8]).length ≥
                  maxSymbols then
                throw DecodeError.tooManySymbols
              else
                table.entry st.2.2.1 >>= fun entry2 =>
                pure (ForInStep.done
                  (some (st.2.2.2.2 ++ [entry1.symbol.toUInt8] ++
                    [entry2.symbol.toUInt8]), st.2.1, st.2.2.1, x1.2,
                    st.2.2.2.2 ++ [entry1.symbol.toUInt8]))
            else
              table.entry st.2.2.1 >>= fun entry2 =>
              x1.2.readValuePad entry2.numBits >>= fun x2 =>
              (if (st.2.2.2.2 ++ [entry1.symbol.toUInt8]).length ≥
                  maxSymbols then
                throw DecodeError.tooManySymbols
              else
                if entry2.numBits > x1.2.remaining then
                  if (st.2.2.2.2 ++ [entry1.symbol.toUInt8] ++
                        [entry2.symbol.toUInt8]).length ≥
                      maxSymbols then
                    throw DecodeError.tooManySymbols
                  else
                    table.entry (entry1.baseline + x1.1) >>=
                      fun nextEntry =>
                    pure (ForInStep.done
                      (some (st.2.2.2.2 ++ [entry1.symbol.toUInt8] ++
                        [entry2.symbol.toUInt8] ++
                        [nextEntry.symbol.toUInt8]), st.2.1, st.2.2.1,
                        x2.2, st.2.2.2.2 ++ [entry1.symbol.toUInt8] ++
                        [entry2.symbol.toUInt8]))
                else
                  pure (ForInStep.yield (none,
                    entry1.baseline + x1.1, entry2.baseline + x2.1,
                    x2.2, st.2.2.2.2 ++ [entry1.symbol.toUInt8] ++
                      [entry2.symbol.toUInt8])))))
        (by
          intro a as st hP
          obtain ⟨hslot, hcount, hsr1, hsr2⟩ := hP
          have hstnone : st.fst = none := by
            rcases hslot with h | h
            · simp at h
            · exact h
          rcases hcount with hne | ⟨hge, hle⟩
          · exact (hne hstnone).elim
          · refine ⟨?_, ?_, ?_⟩
            · by_cases hlen : st.2.2.2.2.length ≥ maxSymbols
              · rw [if_pos hlen]
                throw_leaf
              · rw [if_neg hlen]
                refine bind_ne_impossible_of_ok
                  (Fse.Table.entry_ne table hwf _ hsr1) ?_
                intro entry1 he1
                refine bind_ne_impossible_of_ok
                  (Bits.BackwardBits.readValuePad_ne _ _) ?_
                intro x1 hrv1
                obtain ⟨v1, r1'⟩ := x1
                by_cases hover1 :
                    entry1.numBits > st.2.2.2.1.remaining
                · rw [if_pos hover1]
                  by_cases hcap1 : (st.2.2.2.2 ++
                        [entry1.symbol.toUInt8]).length ≥ maxSymbols
                  · rw [if_pos hcap1]
                    throw_leaf
                  · rw [if_neg hcap1]
                    exact bind_ne_impossible
                      (Fse.Table.entry_ne table hwf _ hsr2)
                      (fun _ => pure_ne_impossible _)
                · rw [if_neg hover1]
                  refine bind_ne_impossible_of_ok
                    (Fse.Table.entry_ne table hwf _ hsr2) ?_
                  intro entry2 he2
                  refine bind_ne_impossible_of_ok
                    (Bits.BackwardBits.readValuePad_ne _ _) ?_
                  intro x2 hrv2
                  obtain ⟨v2, r2'⟩ := x2
                  by_cases hcapM : (st.2.2.2.2 ++
                        [entry1.symbol.toUInt8]).length ≥ maxSymbols
                  · rw [if_pos hcapM]
                    throw_leaf
                  · rw [if_neg hcapM]
                    by_cases hover2 :
                        entry2.numBits > r1'.remaining
                    · rw [if_pos hover2]
                      by_cases hcap2 : (st.2.2.2.2 ++
                            [entry1.symbol.toUInt8] ++
                            [entry2.symbol.toUInt8]).length ≥
                          maxSymbols
                      · rw [if_pos hcap2]
                        throw_leaf
                      · rw [if_neg hcap2]
                        have hsrN : Fse.Table.StateInRange table
                            (entry1.baseline + v1) :=
                          Fse.Table.nextState_inRange table hwf
                            hsr1 he1 hrv1
                        exact bind_ne_impossible
                          (Fse.Table.entry_ne table hwf _ hsrN)
                          (fun _ => pure_ne_impossible _)
                    · rw [if_neg hover2]
                      exact pure_ne_impossible _
            · intro b' hb'
              by_cases hlen : st.2.2.2.2.length ≥ maxSymbols
              · rw [if_pos hlen] at hb'
                simp only [throw_eq_error, Bind.bind,
                  Except.bind_error] at hb'
                cases hb'
              · rw [if_neg hlen] at hb'
                rcases bind_ok_cases hb' with
                  ⟨entry1, he1, hb'⟩
                rcases bind_ok_cases hb' with ⟨x1, hrv1, hb'⟩
                obtain ⟨v1, r1'⟩ := x1
                by_cases hover1 :
                    entry1.numBits > st.2.2.2.1.remaining
                · rw [if_pos hover1] at hb'
                  try dsimp only at hb'
                  by_cases hcap1 : (st.2.2.2.2 ++
                        [entry1.symbol.toUInt8]).length ≥ maxSymbols
                  · rw [if_pos hcap1] at hb'
                    simp only [throw_eq_error, Bind.bind,
                      Except.bind_error] at hb'
                    cases hb'
                  · rw [if_neg hcap1] at hb'
                    rcases bind_ok_cases hb' with
                      ⟨entry2, he2, hb'⟩
                    cases hb'
                · rw [if_neg hover1] at hb'
                  try dsimp only at hb'
                  rcases bind_ok_cases hb' with
                    ⟨entry2, he2, hb'⟩
                  rcases bind_ok_cases hb' with ⟨x2, hrv2, hb'⟩
                  obtain ⟨v2, r2'⟩ := x2
                  by_cases hcapM : (st.2.2.2.2 ++
                        [entry1.symbol.toUInt8]).length ≥ maxSymbols
                  · rw [if_pos hcapM] at hb'
                    simp only [throw_eq_error, Bind.bind,
                      Except.bind_error] at hb'
                    cases hb'
                  · rw [if_neg hcapM] at hb'
                    by_cases hover2 :
                        entry2.numBits > r1'.remaining
                    · rw [if_pos hover2] at hb'
                      try dsimp only at hb'
                      by_cases hcap2 : (st.2.2.2.2 ++
                            [entry1.symbol.toUInt8] ++
                            [entry2.symbol.toUInt8]).length ≥
                          maxSymbols
                      · rw [if_pos hcap2] at hb'
                        simp only [throw_eq_error, Bind.bind,
                          Except.bind_error] at hb'
                        cases hb'
                      · rw [if_neg hcap2] at hb'
                        rcases bind_ok_cases hb' with
                          ⟨nextEntry, he3, hb'⟩
                        cases hb'
                    · rw [if_neg hover2] at hb'
                      cases hb'
                      refine ⟨Or.inr rfl, Or.inr ⟨?_, ?_⟩, ?_,
                        ?_⟩
                      · dsimp only
                        simp only [List.length_append,
                          List.length_cons, List.length_nil]
                        simp only [List.length_cons] at hge
                        omega
                      · dsimp only
                        simp only [List.length_append,
                          List.length_cons, List.length_nil]
                        omega
                      · exact Fse.Table.nextState_inRange table
                          hwf hsr1 he1 hrv1
                      · exact Fse.Table.nextState_inRange table
                          hwf hsr2 he2 hrv2
            · intro b' hb'
              by_cases hlen : st.2.2.2.2.length ≥ maxSymbols
              · rw [if_pos hlen] at hb'
                simp only [throw_eq_error, Bind.bind,
                  Except.bind_error] at hb'
                cases hb'
              · rw [if_neg hlen] at hb'
                rcases bind_ok_cases hb' with
                  ⟨entry1, he1, hb'⟩
                rcases bind_ok_cases hb' with ⟨x1, hrv1, hb'⟩
                by_cases hover1 :
                    entry1.numBits > st.2.2.2.1.remaining
                · rw [if_pos hover1] at hb'
                  by_cases hcap1 : (st.2.2.2.2 ++
                        [entry1.symbol.toUInt8]).length ≥ maxSymbols
                  · rw [if_pos hcap1] at hb'
                    simp only [throw_eq_error, Bind.bind,
                      Except.bind_error] at hb'
                    cases hb'
                  · rw [if_neg hcap1] at hb'
                    rcases bind_ok_cases hb' with
                      ⟨entry2, he2, hb'⟩
                    cases hb'
                    exact ⟨Or.inl rfl, Or.inl (by simp), hsr1,
                      hsr2⟩
                · rw [if_neg hover1] at hb'
                  rcases bind_ok_cases hb' with
                    ⟨entry2, he2, hb'⟩
                  rcases bind_ok_cases hb' with ⟨x2, hrv2, hb'⟩
                  by_cases hcapM : (st.2.2.2.2 ++
                        [entry1.symbol.toUInt8]).length ≥ maxSymbols
                  · rw [if_pos hcapM] at hb'
                    simp only [throw_eq_error, Bind.bind,
                      Except.bind_error] at hb'
                    cases hb'
                  · rw [if_neg hcapM] at hb'
                    by_cases hover2 :
                        entry2.numBits > (x1.2).remaining
                    · rw [if_pos hover2] at hb'
                      try dsimp only at hb'
                      by_cases hcap2 : (st.2.2.2.2 ++
                            [entry1.symbol.toUInt8] ++
                            [entry2.symbol.toUInt8]).length ≥
                          maxSymbols
                      · rw [if_pos hcap2] at hb'
                        simp only [throw_eq_error, Bind.bind,
                          Except.bind_error] at hb'
                        cases hb'
                      · rw [if_neg hcap2] at hb'
                        rcases bind_ok_cases hb' with
                          ⟨nextEntry, he3, hb'⟩
                        cases hb'
                        exact ⟨Or.inl rfl, Or.inl (by simp), hsr1,
                          hsr2⟩
                    · rw [if_neg hover2] at hb'
                      cases hb')
        (by
          refine ⟨Or.inr rfl, Or.inr ⟨?_, ?_⟩, hr1, hr2⟩
          · dsimp only
            simp only [List.length_range, List.length_nil]
            omega
          · dsimp only
            exact Nat.zero_le _)
      rcases bind_error_impossible_cases h with hsub | ⟨st, hsub, h⟩
      · exact hloop.1 hsub
      · have hA := hloop.2 st hsub
        obtain ⟨-, hcount, -, -⟩ := hA
        cases hslot : st.fst with
        | some value =>
          simp only [hslot] at h
          cases h
        | none =>
          rcases hcount with hne | ⟨hge, hle⟩
          · exact hne hslot
          · simp only [List.length_nil] at hge
            omega

/-- Permutations preserve sums of natural numbers. -/
theorem Huffman.buildFromWeights_ne (weights : List Nat)
    (maxCodeBits : Nat) :
    Huffman.buildFromWeights weights maxCodeBits ≠
      .error .impossible := by
  intro h
  simp only [Huffman.buildFromWeights] at h
  rcases bind_error_impossible_cases h with hsub | ⟨weightSum, hsub, h⟩
  · exact forIn_ne_impossible (by
      intro w st
      split
      · throw_leaf
      · split <;> exact pure_ne_impossible _) _ hsub
  · by_cases hw : (weightSum == 0) = true
    · rw [ite_eq_left hw] at h
      simp [throw_eq_error, Bind.bind, Except.bind] at h
    · rw [ite_eq_right hw] at h
      by_cases hl : ((2 ^ (Fse.highestBit weightSum + 1) - weightSum)
          == 0 || ((2 ^ (Fse.highestBit weightSum + 1) - weightSum)
            &&& ((2 ^ (Fse.highestBit weightSum + 1) - weightSum)
              - 1)) != 0) = true
      · rw [ite_eq_left hl] at h
        simp [throw_eq_error, Bind.bind, Except.bind] at h
      · rw [ite_eq_right hl] at h
        by_cases hc : List.countP (fun x => x != 0)
            (weights ++ [Fse.highestBit
              (2 ^ (Fse.highestBit weightSum + 1) - weightSum) + 1]) < 2
        · rw [ite_eq_left hc] at h
          simp [throw_eq_error, Bind.bind, Except.bind] at h
        · rw [ite_eq_right hc] at h
          by_cases hone : (!(weights ++ [Fse.highestBit
              (2 ^ (Fse.highestBit weightSum + 1) - weightSum)
                + 1]).contains 1) = true
          · rw [ite_eq_left hone] at h
            simp [throw_eq_error, Bind.bind, Except.bind] at h
          · rw [ite_eq_right hone] at h
            let symbolBits : List (Nat × Nat) :=
              (weights ++ [Fse.highestBit
                (2 ^ (Fse.highestBit weightSum + 1) - weightSum) + 1]).zipIdx.map
                (fun (weight, symbol) =>
                  (symbol, if weight == 0 then 0
                    else Fse.highestBit weightSum + 1 + 1 - weight))
            have hdepthStep : ∀ (x : Nat × Nat) (as : List (Nat × Nat))
                (st : Nat),
                (∀ p ∈ symbolBits, p ∈ (x :: as) ∨ p.snd <= st) →
                (fun x st => (pure (ForInStep.yield
                    (max st x.snd)) : DecodeResult (ForInStep Nat))) x st ≠ Except.error DecodeError.impossible ∧
                (∀ b', (fun x st => (pure (ForInStep.yield
                    (max st x.snd)) : DecodeResult (ForInStep Nat))) x st = Except.ok (.yield b') →
                  ∀ p ∈ symbolBits, p ∈ as ∨ p.snd <= b') ∧
                ∀ b', (fun x st => (pure (ForInStep.yield
                    (max st x.snd)) : DecodeResult (ForInStep Nat))) x st = Except.ok (.done b') →
                  ∀ p ∈ symbolBits, p ∈ ([] : List (Nat × Nat)) ∨
                    p.snd <= b' := by
              intro x as st hP
              obtain ⟨sym, nb⟩ := x
              refine ⟨by exact pure_ne_impossible _,
                ?_, ?_⟩
              · intro b' hb'
                have hb2 : (pure (ForInStep.yield (max st nb)) :
                    DecodeResult (ForInStep Nat)) =
                    .ok (.yield b') := hb'
                cases hb2
                intro p hp
                by_cases hpa : p ∈ as
                · exact Or.inl hpa
                · have hp2 := hP p hp
                  cases hp2 with
                  | inl hm =>
                    rw [List.mem_cons] at hm
                    cases hm with
                    | inl he =>
                      subst he
                      exact Or.inr (Nat.le_max_right _ _)
                    | inr hm => exact absurd hm hpa
                  | inr hle =>
                    exact Or.inr (Nat.le_trans hle (Nat.le_max_left _ _))
              · intro b' hb'
                have hb2 : (pure (ForInStep.yield (max st nb)) :
                    DecodeResult (ForInStep Nat)) =
                    .ok (.done b') := hb'
                cases hb2
            have hdepthInit : ∀ p ∈ symbolBits,
                p ∈ symbolBits ∨ p.snd <= 0 := by
              intro p hp
              exact Or.inl hp
            rcases bind_error_impossible_cases h with
              hsub | ⟨depth, hsub, h⟩
            · exact (forIn_preserves_ne (P := fun xs st => ∀ p ∈ symbolBits, p ∈ xs ∨ p.snd <= st) hdepthStep hdepthInit).1 hsub
            · have hdepthAll : ∀ p ∈ symbolBits, p.snd <= depth := by
                have hfinal :=
                  (forIn_preserves_ne (P := fun xs st => ∀ p ∈ symbolBits, p ∈ xs ∨ p.snd <= st) hdepthStep hdepthInit).2 depth hsub
                intro p hp
                have := hfinal p hp
                cases this with
                | inl hm => simp at hm
                | inr hle => exact hle
              by_cases hd1 : depth > maxCodeBits
              · rw [ite_eq_left hd1] at h
                simp [throw_eq_error, Bind.bind, Except.bind] at h
              · rw [ite_eq_right hd1] at h
                have hfill : ∀ (base : Nat) (count : Nat)
                    (entry : Huffman.Entry)
                    (arr0 : Array Huffman.Entry),
                    arr0.size = 2 ^ depth →
                    base + count ≤ arr0.size →
                    (forIn (List.range count) arr0
                        (fun offset arr =>
                          arr.setOrImpossible (base + offset) entry >>=
                            fun arr3 =>
                            pure (ForInStep.yield arr3)) ≠
                        .error .impossible) ∧
                      ∀ arr', forIn (List.range count) arr0
                          (fun offset arr =>
                            arr.setOrImpossible (base + offset)
                                entry >>= fun arr3 =>
                              pure (ForInStep.yield arr3)) =
                            .ok arr' →
                        arr'.size = 2 ^ depth := by
                  intro base count entry arr0 hsize hle
                  have hstep : ∀ (offset : Nat) (as2 : List Nat)
                      (arr2 : Array Huffman.Entry),
                      (arr2.size = 2 ^ depth ∧
                          ∀ o ∈ offset :: as2, o < count) →
                      (fun offset arr =>
                          arr.setOrImpossible (base + offset) entry >>=
                            fun arr3 =>
                            pure (ForInStep.yield arr3)) offset arr2 ≠
                          .error .impossible ∧
                        (∀ b', (fun offset arr =>
                              arr.setOrImpossible (base + offset)
                                  entry >>= fun arr3 =>
                                pure (ForInStep.yield arr3)) offset
                              arr2 = .ok (.yield b') →
                            b'.size = 2 ^ depth ∧
                              ∀ o ∈ as2, o < count) ∧
                        ∀ b', (fun offset arr =>
                              arr.setOrImpossible (base + offset)
                                  entry >>= fun arr3 =>
                                pure (ForInStep.yield arr3)) offset
                              arr2 = .ok (.done b') →
                            b'.size = 2 ^ depth ∧
                              ∀ o ∈ ([] : List Nat), o < count := by
                    intro offset as2 arr2 hP2
                    obtain ⟨hsize2, hmem2⟩ := hP2
                    have hoff := hmem2 offset (by simp)
                    have hbound : base + offset < arr2.size := by omega
                    refine ⟨?_, ?_, ?_⟩
                    · exact bind_ne_impossible
                        (setOrImpossible_ne_of_lt hbound)
                        (fun _ => pure_ne_impossible _)
                    · intro b' hb'
                      rcases bind_ok_cases hb' with
                        ⟨arr3, hset, hpure⟩
                      cases hpure
                      refine ⟨?_, fun o ho =>
                        hmem2 o (List.mem_cons_of_mem _ ho)⟩
                      unfold Array.setOrImpossible at hset
                      rw [dif_pos hbound] at hset
                      cases hset
                      rw [Array.size_set]
                      exact hsize2
                    · intro b' hb'
                      rcases bind_ok_cases hb' with
                        ⟨arr3, hset, hpure⟩
                      cases hpure
                  obtain ⟨hne, hfin⟩ := forIn_preserves_ne
                    (P := fun (ys : List Nat)
                        (arr : Array Huffman.Entry) =>
                      arr.size = 2 ^ depth ∧
                        ∀ o ∈ ys, o < count) hstep
                    ⟨hsize, fun o ho => List.mem_range.mp ho⟩
                  exact ⟨hne, fun arr' harr' => (hfin arr' harr').1⟩
                have hmidFact : ∀ (weight : Nat)
                    (st : Array Huffman.Entry × Nat),
                    st.1.size = 2 ^ depth →
                    (forIn symbolBits st
                        (fun (p : Nat × Nat)
                            (st3 : Array Huffman.Entry × Nat) =>
                          if (p.2 == Fse.highestBit weightSum +
                                1 + 1 - weight) = true then
                            if st3.2 + 2 ^ (depth - (Fse.highestBit
                                  weightSum + 1 + 1 - weight)) >
                                st3.1.size then
                              Except.bind
                                (throw DecodeError.incompleteCode :
                                  DecodeResult Unit)
                                (fun _ => Except.bind
                                  (forIn (List.range' 0
                                      (2 ^ (depth - (Fse.highestBit
                                        weightSum + 1 + 1 - weight)) -
                                        0)) st3.1
                                    (fun offset arr =>
                                      Except.bind
                                        (arr.setOrImpossible
                                            (st3.2 + offset)
                                          { symbol := p.1,
                                            numBits := Fse.highestBit
                                              weightSum + 1 + 1 -
                                                weight })
                                        (fun arr3 => pure
                                          (ForInStep.yield arr3))))
                                  (fun arr' => pure
                                    (ForInStep.yield
                                      (arr', st3.2 + 2 ^ (depth -
                                        (Fse.highestBit weightSum +
                                          1 + 1 - weight))))))
                            else
                              Except.bind
                                (forIn (List.range' 0
                                    (2 ^ (depth - (Fse.highestBit
                                      weightSum + 1 + 1 - weight)) -
                                      0)) st3.1
                                  (fun offset arr =>
                                    Except.bind
                                      (arr.setOrImpossible
                                          (st3.2 + offset)
                                        { symbol := p.1,
                                          numBits := Fse.highestBit
                                            weightSum + 1 + 1 -
                                              weight })
                                      (fun arr3 => pure
                                        (ForInStep.yield arr3))))
                                (fun arr' => pure (ForInStep.yield
                                  (arr', st3.2 + 2 ^ (depth -
                                    (Fse.highestBit weightSum +
                                      1 + 1 - weight)))))
                          else pure (ForInStep.yield st3))) ≠
                          .error .impossible ∧
                        ∀ fin, (forIn symbolBits st
                          (fun (p : Nat × Nat)
                              (st3 : Array Huffman.Entry × Nat) =>
                            if (p.2 == Fse.highestBit weightSum +
                                  1 + 1 - weight) = true then
                              if st3.2 + 2 ^ (depth - (Fse.highestBit
                                    weightSum + 1 + 1 - weight)) >
                                  st3.1.size then
                                Except.bind
                                  (throw DecodeError.incompleteCode :
                                    DecodeResult Unit)
                                  (fun _ => Except.bind
                                    (forIn (List.range' 0
                                        (2 ^ (depth - (Fse.highestBit
                                          weightSum + 1 + 1 -
                                            weight)) - 0)) st3.1
                                      (fun offset arr =>
                                        Except.bind
                                          (arr.setOrImpossible
                                              (st3.2 + offset)
                                            { symbol := p.1,
                                              numBits := Fse.highestBit
                                                weightSum + 1 + 1 -
                                                  weight })
                                          (fun arr3 => pure
                                            (ForInStep.yield arr3))))
                                    (fun arr' => pure
                                      (ForInStep.yield
                                        (arr', st3.2 + 2 ^ (depth -
                                          (Fse.highestBit weightSum +
                                            1 + 1 - weight))))))
                              else
                                Except.bind
                                  (forIn (List.range' 0
                                      (2 ^ (depth - (Fse.highestBit
                                        weightSum + 1 + 1 - weight)) -
                                        0)) st3.1
                                    (fun offset arr =>
                                      Except.bind
                                        (arr.setOrImpossible
                                            (st3.2 + offset)
                                          { symbol := p.1,
                                            numBits := Fse.highestBit
                                              weightSum + 1 + 1 -
                                                weight })
                                        (fun arr3 => pure
                                          (ForInStep.yield arr3))))
                                  (fun arr' => pure (ForInStep.yield
                                    (arr', st3.2 + 2 ^ (depth -
                                      (Fse.highestBit weightSum +
                                        1 + 1 - weight)))))
                            else pure (ForInStep.yield st3)) =
                          .ok fin → fin.1.size = 2 ^ depth) := by
                  intro weight st hst
                  refine forIn_preserves_ne
                    (P := fun (xs : List (Nat × Nat))
                        (st2 : Array Huffman.Entry × Nat) =>
                      st2.1.size = 2 ^ depth) ?_ hst
                  intro x as2 st2 hP2
                  obtain ⟨symbol, symbolNumBits⟩ := x
                  obtain ⟨entries2, nextIndex2⟩ := st2
                  refine ⟨?_, ?_, ?_⟩
                  · dsimp only
                    by_cases hmatch : (symbolNumBits ==
                        Fse.highestBit weightSum + 1 + 1 - weight) = true
                    · rw [if_pos hmatch]
                      by_cases hbig : nextIndex2 +
                          2 ^ (depth - (Fse.highestBit weightSum +
                            1 + 1 - weight)) > entries2.size
                      · rw [if_pos hbig]
                        throw_leaf
                      · rw [if_neg hbig]
                        have hle : nextIndex2 +
                            2 ^ (depth - (Fse.highestBit weightSum +
                              1 + 1 - weight)) ≤ entries2.size := by
                          omega
                        simp only [Nat.sub_zero,
                          ← List.range_eq_range']
                        exact bind_ne_impossible
                          (hfill nextIndex2
                            (2 ^ (depth - (Fse.highestBit weightSum +
                              1 + 1 - weight)))
                            { symbol := symbol,
                              numBits := Fse.highestBit weightSum +
                                1 + 1 - weight } entries2 hP2 hle).1
                          (fun _ => pure_ne_impossible _)
                    · rw [if_neg hmatch]
                      exact pure_ne_impossible _
                  · intro b' hb'
                    dsimp only at hb'
                    by_cases hmatch : (symbolNumBits ==
                        Fse.highestBit weightSum + 1 + 1 - weight) = true
                    · rw [if_pos hmatch] at hb'
                      by_cases hbig : nextIndex2 +
                          2 ^ (depth - (Fse.highestBit weightSum +
                            1 + 1 - weight)) > entries2.size
                      · rw [if_pos hbig] at hb'
                        simp only [throw_eq_error, Bind.bind,
                          Except.bind_error] at hb'
                        cases hb'
                      · rw [if_neg hbig] at hb'
                        have hle : nextIndex2 +
                            2 ^ (depth - (Fse.highestBit weightSum +
                              1 + 1 - weight)) ≤ entries2.size := by
                          omega
                        rcases bind_ok_cases hb' with
                          ⟨entries', hfillEq, hb'⟩
                        cases hb'
                        simp only [Nat.sub_zero,
                          ← List.range_eq_range'] at hfillEq
                        exact (hfill nextIndex2
                          (2 ^ (depth - (Fse.highestBit weightSum +
                            1 + 1 - weight)))
                          { symbol := symbol,
                            numBits := Fse.highestBit weightSum +
                              1 + 1 - weight } entries2 hP2 hle).2
                          entries' hfillEq
                    · rw [if_neg hmatch] at hb'
                      cases hb'
                      exact hP2
                  · intro b' hb'
                    dsimp only at hb'
                    by_cases hmatch : (symbolNumBits ==
                        Fse.highestBit weightSum + 1 + 1 - weight) = true
                    · rw [if_pos hmatch] at hb'
                      by_cases hbig : nextIndex2 +
                          2 ^ (depth - (Fse.highestBit weightSum +
                            1 + 1 - weight)) > entries2.size
                      · rw [if_pos hbig] at hb'
                        simp only [throw_eq_error, Bind.bind,
                          Except.bind_error] at hb'
                        cases hb'
                      · rw [if_neg hbig] at hb'
                        rcases bind_ok_cases hb' with
                          ⟨entries', hfillEq, hb'⟩
                        cases hb'
                    · rw [if_neg hmatch] at hb'
                      cases hb'
                rcases bind_error_impossible_cases h with
                  hsub | ⟨fin, hsub, h⟩
                · simp only
                    [Std.Legacy.Range.forIn_eq_forIn_range'] at hsub
                  dsimp only [Std.Legacy.Range.size] at hsub
                  simp only [Nat.add_sub_cancel, Nat.div_one] at hsub
                  refine (forIn_preserves_ne
                      (P := fun (ws : List Nat)
                          (st : Array Huffman.Entry × Nat) =>
                        st.1.size = 2 ^ depth) ?_ ?_).1 hsub
                  · intro weight ws st hP
                    obtain ⟨entries, nextIndex⟩ := st
                    have hmid := hmidFact weight (entries, nextIndex)
                      hP
                    refine ⟨?_, ?_, ?_⟩
                    · dsimp only
                      exact bind_ne_impossible hmid.1
                        (fun _ => pure_ne_impossible _)
                    · intro b' hb'
                      dsimp only at hb'
                      rcases bind_ok_cases hb' with ⟨st', hst', hb'⟩
                      cases hb'
                      exact hmid.2 st' hst'
                    · intro b' hb'
                      dsimp only at hb'
                      rcases bind_ok_cases hb' with ⟨st', hst', hb'⟩
                      cases hb'
                  · exact Array.size_replicate
                · obtain ⟨entries', nextIndex'⟩ := fin
                  dsimp only at h
                  by_cases hfin : (nextIndex' != entries'.size) = true
                  · rw [ite_eq_left hfin] at h
                    simp only [throw_eq_error, Bind.bind,
                      Except.bind_error] at h
                    cases h
                  · rw [ite_eq_right hfin] at h
                    exact pure_ne_impossible _ h


/-- Every element of a list of scaled code sizes is divisible by
`d` if each term is. -/
theorem Huffman.buildFromWeights_ok {weights : List Nat}
    {maxCodeBits : Nat} {table : Huffman.Table}
    (h : Huffman.buildFromWeights weights maxCodeBits = .ok table) :
    table.maxNumBits ≤ maxCodeBits ∧
      table.entries.size = 2 ^ table.maxNumBits ∧
      ∀ i < table.entries.size,
        ∃ e, table.entries[i]? = some e ∧ e.numBits ≠ 0 := by
  simp only [Huffman.buildFromWeights] at h
  rcases bind_ok_cases h with ⟨weightSum, hsub, h⟩
  by_cases hw : (weightSum == 0) = true
  · rw [ite_eq_left hw] at h
    simp [throw_eq_error, Bind.bind, Except.bind] at h
  · rw [ite_eq_right hw] at h
    by_cases hl : ((2 ^ (Fse.highestBit weightSum + 1) - weightSum)
        == 0 || ((2 ^ (Fse.highestBit weightSum + 1) - weightSum)
          &&& ((2 ^ (Fse.highestBit weightSum + 1) - weightSum)
            - 1)) != 0) = true
    · rw [ite_eq_left hl] at h
      simp [throw_eq_error, Bind.bind, Except.bind] at h
    · rw [ite_eq_right hl] at h
      by_cases hc : List.countP (fun x => x != 0)
          (weights ++ [Fse.highestBit
            (2 ^ (Fse.highestBit weightSum + 1) - weightSum) + 1]) < 2
      · rw [ite_eq_left hc] at h
        simp [throw_eq_error, Bind.bind, Except.bind] at h
      · rw [ite_eq_right hc] at h
        by_cases hone : (!(weights ++ [Fse.highestBit
            (2 ^ (Fse.highestBit weightSum + 1) - weightSum)
              + 1]).contains 1) = true
        · rw [ite_eq_left hone] at h
          simp [throw_eq_error, Bind.bind, Except.bind] at h
        · rw [ite_eq_right hone] at h
          let symbolBits : List (Nat × Nat) :=
            (weights ++ [Fse.highestBit
              (2 ^ (Fse.highestBit weightSum + 1) - weightSum) + 1]).zipIdx.map
              (fun (weight, symbol) =>
                (symbol, if weight == 0 then 0
                  else Fse.highestBit weightSum + 1 + 1 - weight))
          have hdepthStep : ∀ (x : Nat × Nat) (as : List (Nat × Nat))
              (st : Nat),
              (∀ p ∈ symbolBits, p ∈ (x :: as) ∨ p.snd <= st) →
              (fun x st => (pure (ForInStep.yield
                  (max st x.snd)) : DecodeResult (ForInStep Nat))) x st ≠ Except.error DecodeError.impossible ∧
              (∀ b', (fun x st => (pure (ForInStep.yield
                  (max st x.snd)) : DecodeResult (ForInStep Nat))) x st = Except.ok (.yield b') →
                ∀ p ∈ symbolBits, p ∈ as ∨ p.snd <= b') ∧
              ∀ b', (fun x st => (pure (ForInStep.yield
                  (max st x.snd)) : DecodeResult (ForInStep Nat))) x st = Except.ok (.done b') →
                ∀ p ∈ symbolBits, p ∈ ([] : List (Nat × Nat)) ∨
                  p.snd <= b' := by
            intro x as st hP
            obtain ⟨sym, nb⟩ := x
            refine ⟨by exact pure_ne_impossible _,
              ?_, ?_⟩
            · intro b' hb'
              have hb2 : (pure (ForInStep.yield (max st nb)) :
                  DecodeResult (ForInStep Nat)) =
                  .ok (.yield b') := hb'
              cases hb2
              intro p hp
              by_cases hpa : p ∈ as
              · exact Or.inl hpa
              · have hp2 := hP p hp
                cases hp2 with
                | inl hm =>
                  rw [List.mem_cons] at hm
                  cases hm with
                  | inl he =>
                    subst he
                    exact Or.inr (Nat.le_max_right _ _)
                  | inr hm => exact absurd hm hpa
                | inr hle =>
                  exact Or.inr (Nat.le_trans hle (Nat.le_max_left _ _))
            · intro b' hb'
              have hb2 : (pure (ForInStep.yield (max st nb)) :
                  DecodeResult (ForInStep Nat)) =
                  .ok (.done b') := hb'
              cases hb2
          have hdepthInit : ∀ p ∈ symbolBits,
              p ∈ symbolBits ∨ p.snd <= 0 := by
            intro p hp
            exact Or.inl hp
          rcases bind_ok_cases h with ⟨depth, hsub, h⟩
          have hdepthAll : ∀ p ∈ symbolBits, p.snd <= depth := by
            have hfinal :=
              (forIn_preserves_ne (P := fun xs st => ∀ p ∈ symbolBits, p ∈ xs ∨ p.snd <= st) hdepthStep hdepthInit).2 depth hsub
            intro p hp
            have := hfinal p hp
            cases this with
            | inl hm => simp at hm
            | inr hle => exact hle
          by_cases hd1 : depth > maxCodeBits
          · rw [ite_eq_left hd1] at h
            simp [throw_eq_error, Bind.bind, Except.bind] at h
          · rw [ite_eq_right hd1] at h
            have hdepthLe : depth ≤ maxCodeBits := by omega
            have hfillOk : ∀ (nextIndex : Nat) (slotCount : Nat)
                (entry : Huffman.Entry),
                entry.numBits ≠ 0 →
                ∀ (arr0 : Array Huffman.Entry),
                arr0.size = 2 ^ depth →
                nextIndex + slotCount ≤ arr0.size →
                (∀ i < nextIndex, ∃ e, arr0[i]? = some e ∧
                    e.numBits ≠ 0) →
                (forIn (List.range slotCount) arr0
                    (fun offset arr =>
                      arr.setOrImpossible (nextIndex + offset)
                          entry >>= fun arr3 =>
                        pure (ForInStep.yield arr3)) ≠
                    .error .impossible) ∧
                  ∀ arr', forIn (List.range slotCount) arr0
                      (fun offset arr =>
                        arr.setOrImpossible (nextIndex + offset)
                            entry >>= fun arr3 =>
                          pure (ForInStep.yield arr3)) =
                        .ok arr' →
                    arr'.size = 2 ^ depth ∧
                      ∀ i < nextIndex + slotCount,
                        ∃ e, arr'[i]? = some e ∧ e.numBits ≠ 0 := by
              intro nextIndex slotCount entry hentryNe arr0 hsize0
                hle0 hbelow0
              have hstep : ∀ (offset : Nat) (as2 : List Nat)
                  (arr2 : Array Huffman.Entry),
                  (arr2.size = 2 ^ depth ∧
                      (∀ i < nextIndex, ∃ e, arr2[i]? = some e ∧
                        e.numBits ≠ 0) ∧
                      (∀ o, o < slotCount → o ∉ offset :: as2 →
                        ∃ e, arr2[nextIndex + o]? = some e ∧
                          e.numBits ≠ 0) ∧
                      ∀ o ∈ offset :: as2, o < slotCount) →
                  (fun offset arr =>
                      arr.setOrImpossible (nextIndex + offset)
                          entry >>= fun arr3 =>
                        pure (ForInStep.yield arr3)) offset arr2 ≠
                      .error .impossible ∧
                    (∀ b', (fun offset arr =>
                          arr.setOrImpossible (nextIndex + offset)
                              entry >>= fun arr3 =>
                            pure (ForInStep.yield arr3)) offset
                          arr2 = .ok (.yield b') →
                        b'.size = 2 ^ depth ∧
                          (∀ i < nextIndex, ∃ e, b'[i]? = some e ∧
                            e.numBits ≠ 0) ∧
                          (∀ o, o < slotCount → o ∉ as2 →
                            ∃ e, b'[nextIndex + o]? = some e ∧
                              e.numBits ≠ 0) ∧
                          ∀ o ∈ as2, o < slotCount) ∧
                    ∀ b', (fun offset arr =>
                          arr.setOrImpossible (nextIndex + offset)
                              entry >>= fun arr3 =>
                            pure (ForInStep.yield arr3)) offset
                          arr2 = .ok (.done b') →
                        b'.size = 2 ^ depth ∧
                          (∀ i < nextIndex, ∃ e, b'[i]? = some e ∧
                            e.numBits ≠ 0) ∧
                          (∀ o, o < slotCount →
                            o ∉ ([] : List Nat) →
                            ∃ e, b'[nextIndex + o]? = some e ∧
                              e.numBits ≠ 0) ∧
                          ∀ o ∈ ([] : List Nat), o < slotCount := by
                intro offset as2 arr2 hP2
                obtain ⟨hsize2, hbelow, hmid, hmem⟩ := hP2
                have hoff := hmem offset (by simp)
                have hbound : nextIndex + offset < arr2.size := by
                  omega
                refine ⟨?_, ?_, ?_⟩
                · exact bind_ne_impossible
                    (setOrImpossible_ne_of_lt hbound)
                    (fun _ => pure_ne_impossible _)
                · intro b' hb'
                  rcases bind_ok_cases hb' with ⟨arr3, hset, hpure⟩
                  cases hpure
                  unfold Array.setOrImpossible at hset
                  rw [dif_pos hbound] at hset
                  cases hset
                  refine ⟨?_, ?_, ?_, fun o ho =>
                    hmem o (List.mem_cons_of_mem _ ho)⟩
                  · rw [Array.size_set]
                    exact hsize2
                  · intro i hi
                    obtain ⟨e, he, hne⟩ := hbelow i hi
                    refine ⟨e, ?_, hne⟩
                    rw [Array.getElem?_set, if_neg (show
                        ¬(nextIndex + offset = i) by omega)]
                    exact he
                  · intro o ho hno
                    by_cases hoe : o = offset
                    · subst hoe
                      refine ⟨entry, ?_, hentryNe⟩
                      rw [Array.getElem?_set, if_pos rfl]
                    · obtain ⟨e, he, hne⟩ := hmid o ho (by
                        intro hm
                        rcases List.mem_cons.mp hm with hh | hh
                        · exact hoe hh
                        · exact hno hh)
                      refine ⟨e, ?_, hne⟩
                      rw [Array.getElem?_set, if_neg (show
                          ¬(nextIndex + offset = nextIndex + o) by
                        omega)]
                      exact he
                · intro b' hb'
                  rcases bind_ok_cases hb' with ⟨arr3, hset, hpure⟩
                  cases hpure
              obtain ⟨hne, hfin⟩ := forIn_preserves_ne
                (P := fun (ys : List Nat)
                    (arr : Array Huffman.Entry) =>
                  arr.size = 2 ^ depth ∧
                    (∀ i < nextIndex, ∃ e, arr[i]? = some e ∧
                      e.numBits ≠ 0) ∧
                    (∀ o, o < slotCount → o ∉ ys →
                      ∃ e, arr[nextIndex + o]? = some e ∧
                        e.numBits ≠ 0) ∧
                    ∀ o ∈ ys, o < slotCount) hstep
                ⟨hsize0, hbelow0, fun o ho hno =>
                  (hno (List.mem_range.mpr ho)).elim,
                  fun o ho => List.mem_range.mp ho⟩
              refine ⟨hne, fun arr' harr' => ?_⟩
              obtain ⟨hsize', hbelow', hmid', -⟩ := hfin arr' harr'
              refine ⟨hsize', fun i hi => ?_⟩
              by_cases hi2 : i < nextIndex
              · exact hbelow' i hi2
              · have ho : i - nextIndex < slotCount := by omega
                obtain ⟨e, he, hne⟩ := hmid' (i - nextIndex) ho
                  (by simp)
                have hbase : nextIndex + (i - nextIndex) = i :=
                  Nat.add_sub_cancel' (by omega)
                rw [hbase] at he
                exact ⟨e, he, hne⟩
            rcases bind_ok_cases h with ⟨fin, hfillLoop, h⟩
            obtain ⟨entries', nextIndex'⟩ := fin
            simp only
              [Std.Legacy.Range.forIn_eq_forIn_range'] at hfillLoop
            dsimp only [Std.Legacy.Range.size] at hfillLoop
            simp only [Nat.add_sub_cancel, Nat.div_one] at hfillLoop
            have hmidFact : ∀ (weight : Nat)
                (hW : weight ≤ Fse.highestBit weightSum + 1)
                (st : Array Huffman.Entry × Nat),
                (st.1.size = 2 ^ depth ∧ st.2 ≤ st.1.size ∧
                  (∀ i < st.2, ∃ e, st.1[i]? = some e ∧
                    e.numBits ≠ 0)) →
                (forIn symbolBits st
                    (fun (p : Nat × Nat)
                        (st3 : Array Huffman.Entry × Nat) =>
                      if (p.2 == Fse.highestBit weightSum +
                            1 + 1 - weight) = true then
                        if st3.2 + 2 ^ (depth - (Fse.highestBit
                              weightSum + 1 + 1 - weight)) >
                            st3.1.size then
                          Except.bind
                            (throw DecodeError.incompleteCode :
                              DecodeResult Unit)
                            (fun _ => Except.bind
                              (forIn (List.range' 0
                                  (2 ^ (depth - (Fse.highestBit
                                    weightSum + 1 + 1 - weight)) -
                                    0)) st3.1
                                (fun offset arr =>
                                  Except.bind
                                    (arr.setOrImpossible
                                        (st3.2 + offset)
                                      { symbol := p.1,
                                        numBits := Fse.highestBit
                                          weightSum + 1 + 1 -
                                            weight })
                                    (fun arr3 => pure
                                      (ForInStep.yield arr3))))
                              (fun arr' => pure
                                (ForInStep.yield
                                  (arr', st3.2 + 2 ^ (depth -
                                    (Fse.highestBit weightSum +
                                      1 + 1 - weight))))))
                        else
                          Except.bind
                            (forIn (List.range' 0
                                (2 ^ (depth - (Fse.highestBit
                                  weightSum + 1 + 1 - weight)) -
                                  0)) st3.1
                              (fun offset arr =>
                                Except.bind
                                  (arr.setOrImpossible
                                      (st3.2 + offset)
                                    { symbol := p.1,
                                      numBits := Fse.highestBit
                                        weightSum + 1 + 1 -
                                          weight })
                                  (fun arr3 => pure
                                    (ForInStep.yield arr3))))
                            (fun arr' => pure (ForInStep.yield
                              (arr', st3.2 + 2 ^ (depth -
                                (Fse.highestBit weightSum +
                                  1 + 1 - weight)))))
                      else pure (ForInStep.yield st3))) ≠
                      .error .impossible ∧
                    ∀ fin, (forIn symbolBits st
                      (fun (p : Nat × Nat)
                          (st3 : Array Huffman.Entry × Nat) =>
                        if (p.2 == Fse.highestBit weightSum +
                              1 + 1 - weight) = true then
                          if st3.2 + 2 ^ (depth - (Fse.highestBit
                                weightSum + 1 + 1 - weight)) >
                              st3.1.size then
                            Except.bind
                              (throw DecodeError.incompleteCode :
                                DecodeResult Unit)
                              (fun _ => Except.bind
                                (forIn (List.range' 0
                                    (2 ^ (depth - (Fse.highestBit
                                      weightSum + 1 + 1 -
                                        weight)) - 0)) st3.1
                                  (fun offset arr =>
                                    Except.bind
                                      (arr.setOrImpossible
                                          (st3.2 + offset)
                                        { symbol := p.1,
                                          numBits := Fse.highestBit
                                            weightSum + 1 + 1 -
                                              weight })
                                      (fun arr3 => pure
                                        (ForInStep.yield arr3))))
                                (fun arr' => pure
                                  (ForInStep.yield
                                    (arr', st3.2 + 2 ^ (depth -
                                      (Fse.highestBit weightSum +
                                        1 + 1 - weight))))))
                          else
                            Except.bind
                              (forIn (List.range' 0
                                  (2 ^ (depth - (Fse.highestBit
                                    weightSum + 1 + 1 - weight)) -
                                    0)) st3.1
                                (fun offset arr =>
                                  Except.bind
                                    (arr.setOrImpossible
                                        (st3.2 + offset)
                                      { symbol := p.1,
                                        numBits := Fse.highestBit
                                          weightSum + 1 + 1 -
                                            weight })
                                    (fun arr3 => pure
                                      (ForInStep.yield arr3))))
                              (fun arr' => pure (ForInStep.yield
                                (arr', st3.2 + 2 ^ (depth -
                                  (Fse.highestBit weightSum +
                                    1 + 1 - weight)))))
                        else pure (ForInStep.yield st3)) =
                      .ok fin →
                      fin.1.size = 2 ^ depth ∧ fin.2 ≤ fin.1.size ∧
                        (∀ i < fin.2, ∃ e, fin.1[i]? = some e ∧
                          e.numBits ≠ 0) ∧
                        ∀ p ∈ ([] : List (Nat × Nat)), p.2 ≤ depth) := by
              intro weight hW st hst
              refine forIn_preserves_ne
                (P := fun (xs : List (Nat × Nat))
                    (st2 : Array Huffman.Entry × Nat) =>
                  st2.1.size = 2 ^ depth ∧ st2.2 ≤ st2.1.size ∧
                    (∀ i < st2.2, ∃ e, st2.1[i]? = some e ∧
                      e.numBits ≠ 0) ∧
                    ∀ p ∈ xs, p.2 ≤ depth) ?_
                ⟨hst.1, hst.2.1, hst.2.2, hdepthAll⟩
              intro x as2 st2 hP2
              obtain ⟨symbol, symbolNumBits⟩ := x
              obtain ⟨entries2, nextIndex2⟩ := st2
              obtain ⟨hsize2, hle2, hfilled2, hrem2⟩ := hP2
              refine ⟨?_, ?_, ?_⟩
              · dsimp only
                by_cases hmatch : (symbolNumBits ==
                    Fse.highestBit weightSum + 1 + 1 - weight) = true
                · rw [if_pos hmatch]
                  by_cases hbig : nextIndex2 +
                      2 ^ (depth - (Fse.highestBit weightSum +
                        1 + 1 - weight)) > entries2.size
                  · rw [if_pos hbig]
                    throw_leaf
                  · rw [if_neg hbig]
                    have hle : nextIndex2 +
                        2 ^ (depth - (Fse.highestBit weightSum +
                          1 + 1 - weight)) ≤ entries2.size := by
                      omega
                    have hnb : Fse.highestBit weightSum + 1 + 1 -
                        weight ≠ 0 := by omega
                    simp only [Nat.sub_zero,
                      ← List.range_eq_range']
                    exact bind_ne_impossible
                      (hfillOk nextIndex2
                        (2 ^ (depth - (Fse.highestBit weightSum +
                          1 + 1 - weight)))
                        { symbol := symbol,
                          numBits := Fse.highestBit weightSum +
                            1 + 1 - weight } hnb entries2
                        hsize2 hle hfilled2).1
                      (fun _ => pure_ne_impossible _)
                · rw [if_neg hmatch]
                  exact pure_ne_impossible _
              · intro b' hb'
                dsimp only at hb'
                by_cases hmatch : (symbolNumBits ==
                    Fse.highestBit weightSum + 1 + 1 - weight) = true
                · rw [if_pos hmatch] at hb'
                  by_cases hbig : nextIndex2 +
                      2 ^ (depth - (Fse.highestBit weightSum +
                        1 + 1 - weight)) > entries2.size
                  · rw [if_pos hbig] at hb'
                    simp only [throw_eq_error, Bind.bind,
                      Except.bind_error] at hb'
                    cases hb'
                  · rw [if_neg hbig] at hb'
                    have hle : nextIndex2 +
                        2 ^ (depth - (Fse.highestBit weightSum +
                          1 + 1 - weight)) ≤ entries2.size := by
                      omega
                    have hnb : Fse.highestBit weightSum + 1 + 1 -
                        weight ≠ 0 := by omega
                    rcases bind_ok_cases hb' with
                      ⟨entries'', hfillEq, hb'⟩
                    cases hb'
                    simp only [Nat.sub_zero,
                      ← List.range_eq_range'] at hfillEq
                    obtain ⟨hsize'', hfilled''⟩ :=
                      (hfillOk nextIndex2
                        (2 ^ (depth - (Fse.highestBit weightSum +
                          1 + 1 - weight)))
                        { symbol := symbol,
                          numBits := Fse.highestBit weightSum +
                            1 + 1 - weight } hnb entries2
                        hsize2 hle hfilled2).2 entries'' hfillEq
                    have hsz : entries2.size = entries''.size := by
                      rw [hsize2, hsize'']
                    refine ⟨hsize'', by
                      show nextIndex2 +
                          2 ^ (depth - (Fse.highestBit weightSum +
                            1 + 1 - weight)) ≤ entries''.size
                      omega, hfilled'',
                      fun p hp =>
                        hrem2 p (List.mem_cons_of_mem _ hp)⟩
                · rw [if_neg hmatch] at hb'
                  cases hb'
                  exact ⟨hsize2, hle2, hfilled2,
                    fun p hp => hrem2 p (List.mem_cons_of_mem _ hp)⟩
              · intro b' hb'
                dsimp only at hb'
                by_cases hmatch : (symbolNumBits ==
                    Fse.highestBit weightSum + 1 + 1 - weight) = true
                · rw [if_pos hmatch] at hb'
                  by_cases hbig : nextIndex2 +
                      2 ^ (depth - (Fse.highestBit weightSum +
                        1 + 1 - weight)) > entries2.size
                  · rw [if_pos hbig] at hb'
                    simp only [throw_eq_error, Bind.bind,
                      Except.bind_error] at hb'
                    cases hb'
                  · rw [if_neg hbig] at hb'
                    rcases bind_ok_cases hb' with
                      ⟨entries'', hfillEq, hb'⟩
                    cases hb'
                · rw [if_neg hmatch] at hb'
                  cases hb'
            have hfinFacts :
                (∀ w ∈ ([] : List Nat),
                  w ≤ Fse.highestBit weightSum + 1) ∧
                entries'.size = 2 ^ depth ∧
                nextIndex' ≤ entries'.size ∧
                ∀ i < nextIndex', ∃ e, entries'[i]? = some e ∧
                  e.numBits ≠ 0 := by
              refine (forIn_preserves_ne
                (P := fun (ws : List Nat)
                    (st : Array Huffman.Entry × Nat) =>
                  (∀ w ∈ ws, w ≤ Fse.highestBit weightSum + 1) ∧
                    st.1.size = 2 ^ depth ∧ st.2 ≤ st.1.size ∧
                    ∀ i < st.2, ∃ e, st.1[i]? = some e ∧
                      e.numBits ≠ 0) ?_ ?_).2 _ hfillLoop
              · intro weight ws st hP
                obtain ⟨entries, nextIndex⟩ := st
                obtain ⟨hboundW, hsize, hleSt, hfilled⟩ := hP
                have hW : weight ≤ Fse.highestBit weightSum + 1 :=
                  hboundW weight (by simp)
                have hmid := hmidFact weight hW (entries, nextIndex)
                  ⟨hsize, hleSt, hfilled⟩
                refine ⟨?_, ?_, ?_⟩
                · dsimp only
                  exact bind_ne_impossible hmid.1
                    (fun _ => pure_ne_impossible _)
                · intro b' hb'
                  dsimp only at hb'
                  rcases bind_ok_cases hb' with ⟨st', hst', hb'⟩
                  cases hb'
                  obtain ⟨hsize', hle', hfilled', -⟩ :=
                    hmid.2 st' hst'
                  exact ⟨fun w hw => hboundW w
                    (List.mem_cons_of_mem _ hw), hsize', hle',
                    hfilled'⟩
                · intro b' hb'
                  dsimp only at hb'
                  rcases bind_ok_cases hb' with ⟨st', hst', hb'⟩
                  cases hb'
              · exact ⟨fun w hw => by
                  have hw2 := List.mem_range'.mp hw
                  omega, Array.size_replicate, Nat.zero_le _,
                  fun i hi => (Nat.not_lt_zero i hi).elim⟩
            dsimp only at h
            by_cases hfin : (nextIndex' != entries'.size) = true
            · rw [ite_eq_left hfin] at h
              simp only [throw_eq_error, Bind.bind,
                Except.bind_error] at h
              cases h
            · rw [ite_eq_right hfin] at h
              cases h
              have hEq : nextIndex' = entries'.size := by
                by_cases hh : nextIndex' = entries'.size
                · exact hh
                · exfalso
                  apply hfin
                  simp [hh]
              refine ⟨hdepthLe, hfinFacts.2.1, fun i hi => ?_⟩
              exact hfinFacts.2.2.2 i (by
                have hi' : i < entries'.size := hi
                omega)



/-- Any number of symbols from a full table never fails
`impossible`: each step inlines the same lookup (peeked index in
range, every slot an entry with `numBits ≠ 0`), which is safe by
the same argument. -/
theorem Huffman.Table.decodeStream_ne (t : Huffman.Table)
    (hsize : t.entries.size = 2 ^ t.maxNumBits)
    (hfull : ∀ i < t.entries.size,
      ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0)
    (r : Bits.BackwardBits) (count : Nat) :
    Huffman.Table.decodeStream t r count ≠ .error .impossible := by
  intro h
  simp only [Huffman.Table.decodeStream] at h
  rcases bind_error_impossible_cases h with hsub | ⟨st, hsub, h⟩
  · simp only [Std.Legacy.Range.forIn_eq_forIn_range'] at hsub
    dsimp only [Std.Legacy.Range.size] at hsub
    simp only [Nat.sub_zero, Nat.add_sub_cancel, Nat.div_one,
      ← List.range_eq_range'] at hsub
    refine forIn_ne_impossible (by
      intro _ st
      obtain ⟨reader, output⟩ := st
      have hindex : reader.peekValue t.maxNumBits < t.entries.size := by
        rw [hsize]
        exact Bits.BackwardBits.peekValue_lt reader t.maxNumBits
      obtain ⟨entry, hget, hnb⟩ := hfull _ hindex
      dsimp only
      simp only [hget]
      by_cases he : entry.numBits = 0
      · exact (hnb he).elim
      · have hcond : (entry.numBits == 0) = false := by simp [he]
        rw [hcond, if_neg (show ¬((false : Bool) = true) by decide)]
        by_cases hrem : reader.remaining < entry.numBits
        · rw [if_pos hrem]
          exact bind_ne_impossible
            (throw_ne_impossible (e := .streamTruncated _)
              (by intro hh; cases hh))
            (fun _ => pure_ne_impossible _)
        · rw [if_neg hrem]
          exact pure_ne_impossible _) _ hsub
  · by_cases hex : (!st.fst.isExhausted) = true
    · rw [ite_eq_left hex] at h
      exact (throw_ne_impossible (e := .streamNotConsumed .huffman)
        (by intro hh; cases hh)) h
    · rw [ite_eq_right hex] at h
      cases h

/-- A successful `Huffman.Table.decodeStream` produces exactly the
requested number of symbols: the loop appends one byte per step. -/
theorem Huffman.Table.decodeStream_length (t : Huffman.Table)
    (hsize : t.entries.size = 2 ^ t.maxNumBits)
    (hfull : ∀ i < t.entries.size,
      ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0)
    (r : Bits.BackwardBits) (count : Nat)
    {output : Array UInt8} {reader' : Bits.BackwardBits}
    (h : Huffman.Table.decodeStream t r count = .ok (output, reader')) :
    output.size = count := by
  simp only [Huffman.Table.decodeStream] at h
  rcases bind_ok_cases h with ⟨st, hloop, hrest⟩
  simp only [Std.Legacy.Range.forIn_eq_forIn_range'] at hloop
  dsimp only [Std.Legacy.Range.size] at hloop
  simp only [Nat.sub_zero, Nat.add_sub_cancel, Nat.div_one,
    ← List.range_eq_range'] at hloop
  have hlen : st.snd.size = count := by
    have hfinal := (forIn_preserves_ne
      (P := fun (as : List Nat) (st : Bits.BackwardBits × Array UInt8) =>
        st.snd.size + as.length = count)
      (by
        intro _ as st hP
        obtain ⟨reader, output⟩ := st
        refine ⟨?_, ?_, ?_⟩
        · have hindex : reader.peekValue t.maxNumBits <
              t.entries.size := by
            rw [hsize]
            exact Bits.BackwardBits.peekValue_lt reader t.maxNumBits
          obtain ⟨entry, hget, hnb⟩ := hfull _ hindex
          dsimp only
          simp only [hget]
          by_cases he : entry.numBits = 0
          · exact (hnb he).elim
          · have hcond : (entry.numBits == 0) = false := by simp [he]
            rw [hcond, if_neg (show ¬((false : Bool) = true) by decide)]
            by_cases hrem : reader.remaining < entry.numBits
            · rw [if_pos hrem]
              exact bind_ne_impossible
                (throw_ne_impossible (by intro hh; cases hh))
                (fun _ => pure_ne_impossible _)
            · rw [if_neg hrem]
              exact bind_ne_impossible (pure_ne_impossible _)
                (fun _ => pure_ne_impossible _)
        · intro b' hb'
          have hindex : reader.peekValue t.maxNumBits <
              t.entries.size := by
            rw [hsize]
            exact Bits.BackwardBits.peekValue_lt reader t.maxNumBits
          obtain ⟨entry, hget, hnb⟩ := hfull _ hindex
          dsimp only at hb'
          simp only [hget] at hb'
          by_cases he : entry.numBits = 0
          · exact (hnb he).elim
          · have hcond : (entry.numBits == 0) = false := by simp [he]
            rw [hcond, if_neg (show ¬((false : Bool) = true) by decide)]
              at hb'
            by_cases hrem : reader.remaining < entry.numBits
            · rw [if_pos hrem] at hb'
              cases hb'
            · rw [if_neg hrem] at hb'
              cases hb'
              have hP' : output.size + as.length + 1 = count := hP
              show (output.push entry.symbol.toUInt8).size +
                  as.length = count
              rw [Array.size_push]
              omega
        · intro b' hb'
          have hindex : reader.peekValue t.maxNumBits <
              t.entries.size := by
            rw [hsize]
            exact Bits.BackwardBits.peekValue_lt reader t.maxNumBits
          obtain ⟨entry, hget, hnb⟩ := hfull _ hindex
          dsimp only at hb'
          simp only [hget] at hb'
          by_cases he : entry.numBits = 0
          · exact (hnb he).elim
          · have hcond : (entry.numBits == 0) = false := by simp [he]
            rw [hcond, if_neg (show ¬((false : Bool) = true) by decide)]
              at hb'
            by_cases hrem : reader.remaining < entry.numBits
            · rw [if_pos hrem] at hb'
              cases hb'
            · rw [if_neg hrem] at hb'
              cases hb') (by simp)).2 st hloop
    simpa using hfinal
  by_cases hex : (!st.fst.isExhausted) = true
  · rw [ite_eq_left hex] at hrest
    simp [throw_eq_error, Bind.bind, Except.bind] at hrest
  · rw [ite_eq_right hex] at hrest
    cases hrest
    exact hlen

theorem Huffman.decodeHeader_ne (cursor : Bits.Cursor)
    (maxCodeBits : Nat) :
    Huffman.decodeHeader cursor maxCodeBits ≠ .error .impossible := by
  intro h
  simp only [Huffman.decodeHeader] at h
  rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
  · exact Bits.Cursor.readByte_ne cursor hsub
  · obtain ⟨header, cursor⟩ := p
    by_cases hhead : header.toNat >= 128
    · rw [ite_eq_left hhead] at h
      rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
      · exact Bits.Cursor.readBytes_ne _ _ hsub
      · obtain ⟨bytes, cursor⟩ := p
        rcases bind_error_impossible_cases h with hsub | ⟨weights, hsub, h⟩
        · rw [← Array.forIn_toList] at hsub
          refine forIn_ne_impossible ?_ _ hsub
          intro byte st
          exact pure_ne_impossible _
        · rcases bind_error_impossible_cases h with hsub | ⟨table, hsub, h⟩
          · exact Huffman.buildFromWeights_ne _ _ hsub
          · cases h
    · rw [ite_eq_right hhead] at h
      rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
      · exact Bits.Cursor.readBytes_ne _ _ hsub
      · obtain ⟨stream, cursor⟩ := p
        rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
        · exact Fse.decodeTable_ne _ _ _ hsub
        · obtain ⟨weightTable, fwd⟩ := p
          have hwf : weightTable.WellFormed := by
            obtain ⟨log, entries, htab, hlog, hsize, hbounds⟩ :=
              Fse.decodeTable_ok _ _ _ (by decide) hsub
            rw [htab]
            exact ⟨hlog, hsize, fun i hi =>
              ⟨(hbounds i hi).1, (hbounds i hi).2.1⟩⟩
          rcases bind_error_impossible_cases h with hsub | ⟨reader, hsub, h⟩
          · exact Bits.BackwardBits.fromBytes_ne _ _ hsub
          · rcases bind_error_impossible_cases h with
              hsub | ⟨weights, hsub, h⟩
            · exact Fse.Table.decodeInterleaved2_ne _ hwf _ _ hsub
            · rcases bind_error_impossible_cases h with
                hsub | ⟨table, hsub, h⟩
              · exact Huffman.buildFromWeights_ne _ _ hsub
              · cases h


/-- A table produced by `decodeHeader` is complete (whichever
weight representation it used), so literal decoding can rely on
every lookup slot being present. -/
theorem Huffman.decodeHeader_ok (cursor : Bits.Cursor)
    (maxCodeBits : Nat) (table : Huffman.Table)
    (cursor' : Bits.Cursor)
    (h : Huffman.decodeHeader cursor maxCodeBits =
      .ok (table, cursor')) :
    table.maxNumBits ≤ maxCodeBits ∧
      table.entries.size = 2 ^ table.maxNumBits ∧
      ∀ i < table.entries.size,
        ∃ e, table.entries[i]? = some e ∧ e.numBits ≠ 0 := by
  simp only [Huffman.decodeHeader] at h
  rcases bind_ok_cases h with ⟨p, hsub, h⟩
  obtain ⟨header, cursor⟩ := p
  by_cases hhead : header.toNat >= 128
  · rw [ite_eq_left hhead] at h
    rcases bind_ok_cases h with ⟨p, hsub, h⟩
    obtain ⟨bytes, cursor⟩ := p
    rcases bind_ok_cases h with ⟨weights, hsub, h⟩
    rcases bind_ok_cases h with ⟨table', hsub, h⟩
    cases h
    exact Huffman.buildFromWeights_ok hsub
  · rw [ite_eq_right hhead] at h
    rcases bind_ok_cases h with ⟨p, hsub, h⟩
    obtain ⟨stream, cursor⟩ := p
    rcases bind_ok_cases h with ⟨p, hsub, h⟩
    obtain ⟨weightTable, fwd⟩ := p
    rcases bind_ok_cases h with ⟨reader, hsub, h⟩
    rcases bind_ok_cases h with ⟨weights, hsub, h⟩
    rcases bind_ok_cases h with ⟨table', hsub, h⟩
    cases h
    exact Huffman.buildFromWeights_ok hsub

/-! ### Literals -/

theorem Literals.decode4Streams_ne (t : Huffman.Table)
    (hsize : t.entries.size = 2 ^ t.maxNumBits)
    (hfull : ∀ i < t.entries.size,
      ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0)
    (streams : ByteArray) (regenSize : Nat) :
    Literals.decode4Streams t streams regenSize ≠
      .error .impossible := by
  intro h
  simp only [Literals.decode4Streams] at h
  by_cases hmin : regenSize < Literals.minFourStreamRegeneratedSize
  · rw [ite_eq_left hmin] at h
    simp [throw_eq_error, Bind.bind, Except.bind] at h
  · rw [ite_eq_right hmin] at h
    have hmin6 : 6 ≤ regenSize := by
      have h6 : Literals.minFourStreamRegeneratedSize = 6 := rfl
      omega
    rcases bind_error_impossible_cases h with hsub | ⟨p1, hsub, h⟩
    · exact Bits.Cursor.readUIntLE_ne _ _ hsub
    · rcases bind_error_impossible_cases h with hsub | ⟨p2, hsub, h⟩
      · exact Bits.Cursor.readUIntLE_ne _ _ hsub
      · rcases bind_error_impossible_cases h with
          hsub | ⟨p3, hsub, h⟩
        · exact Bits.Cursor.readUIntLE_ne _ _ hsub
        · by_cases hjump :
              streams.size < 6 + p1.fst + p2.fst + p3.fst + 1
          · rw [ite_eq_left hjump] at h
            simp [throw_eq_error, Bind.bind, Except.bind] at h
          · rw [ite_eq_right hjump] at h
            rcases bind_error_impossible_cases h with
              hsub | ⟨st, hsub, h⟩
            · refine forIn_ne_impossible ?_ _ hsub
              intro pair st
              obtain ⟨size, reg⟩ := pair
              refine bind_ne_impossible ?_ ?_
              · exact Bits.BackwardBits.fromBytes_ne _ _
              · intro reader
                refine bind_ne_impossible ?_ ?_
                · exact Huffman.Table.decodeStream_ne t hsize
                    hfull _ _
                · intro p
                  exact pure_ne_impossible _
            · cases h

/-- A successful `Literals.decode4Streams` produces exactly
`regenSize` bytes: each of the four streams contributes its own
regenerated size, and those sizes sum to `regenSize`. -/
theorem Literals.decode4Streams_length (t : Huffman.Table)
    (hsize : t.entries.size = 2 ^ t.maxNumBits)
    (hfull : ∀ i < t.entries.size,
      ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0)
    (streams : ByteArray) (regenSize : Nat)
    {output : Array UInt8}
    (h : Literals.decode4Streams t streams regenSize = .ok output) :
    output.size = regenSize := by
  simp only [Literals.decode4Streams] at h
  by_cases hmin : regenSize < Literals.minFourStreamRegeneratedSize
  · rw [ite_eq_left hmin] at h
    rw [throw_eq_error] at h
    cases h
  · rw [ite_eq_right hmin] at h
    have hmin6 : 6 ≤ regenSize := by
      have h6 : Literals.minFourStreamRegeneratedSize = 6 := rfl
      omega
    rcases bind_ok_cases h with ⟨p1, h1, h⟩
    rcases bind_ok_cases h with ⟨p2, h2, h⟩
    rcases bind_ok_cases h with ⟨p3, h3, h⟩
    by_cases hjump :
        streams.size < 6 + p1.fst + p2.fst + p3.fst + 1
    · rw [ite_eq_left hjump] at h
      rw [throw_eq_error] at h
      cases h
    · rw [ite_eq_right hjump] at h
      rcases bind_ok_cases h with ⟨st, hloop, hfin⟩
      have hlen : st.fst.size = regenSize := by
        have hstep : ∀ (pair : Nat × Nat)
            (pairs : List (Nat × Nat)) (st : Array UInt8 × Nat),
            st.fst.size + ((pair :: pairs).map Prod.snd).sum =
              regenSize →
            ∀ out, (fun (pair : Nat × Nat)
                (st : Array UInt8 × Nat) =>
              Bits.BackwardBits.fromBytes .huffman
                  ((streams.extract 6 streams.size).extract
                    st.snd (st.snd + pair.fst)) >>=
                fun reader =>
                Huffman.Table.decodeStream t reader pair.snd >>=
                  fun decoded =>
                  pure (ForInStep.yield
                    (st.fst ++ decoded.fst,
                      st.snd + pair.fst))) pair st =
                .ok out →
              ∃ y, out = .yield y ∧
                y.fst.size + (pairs.map Prod.snd).sum = regenSize := by
          intro pair pairs st hP out hout
          rcases bind_ok_cases hout with ⟨reader, hreader, hout⟩
          rcases bind_ok_cases hout with ⟨decoded, hdecoded, hout⟩
          cases hout
          refine ⟨(st.fst ++ decoded.fst, st.snd + pair.fst), rfl, ?_⟩
          have hdecodedLength : decoded.fst.size = pair.snd :=
            Huffman.Table.decodeStream_length t hsize hfull reader
              pair.snd hdecoded
          show (st.fst ++ decoded.fst).size +
              (pairs.map Prod.snd).sum = regenSize
          rw [Array.size_append, hdecodedLength]
          simp only [List.map_cons, List.sum_cons] at hP
          omega
        have hinit : (#[] : Array UInt8).size +
            (([p1.fst, p2.fst, p3.fst,
              streams.size - 6 - p1.fst - p2.fst - p3.fst].zip
              [(regenSize + 3) / 4, (regenSize + 3) / 4,
                (regenSize + 3) / 4,
                regenSize - 3 * ((regenSize + 3) / 4)]).map
              Prod.snd).sum = regenSize := by
          simp only [Array.size_empty]
          have hzip : ([p1.fst, p2.fst, p3.fst,
                streams.size - 6 - p1.fst - p2.fst - p3.fst].zip
              [(regenSize + 3) / 4, (regenSize + 3) / 4,
                (regenSize + 3) / 4,
                regenSize - 3 * ((regenSize + 3) / 4)]).map
                Prod.snd =
              [(regenSize + 3) / 4, (regenSize + 3) / 4,
                (regenSize + 3) / 4,
                regenSize - 3 * ((regenSize + 3) / 4)] := by
            apply List.map_snd_zip
            simp
          rw [hzip]
          simp only [List.sum_cons, List.sum_nil]
          omega
        have hfinal := forIn_ok_invariant
          (P := fun (pairs : List (Nat × Nat))
              (st : Array UInt8 × Nat) =>
            st.fst.size + (pairs.map Prod.snd).sum = regenSize)
          hstep hinit hloop
        simpa using hfinal
      cases hfin
      exact hlen

theorem Literals.parseHeader_ne (bytes : ByteArray) :
    Literals.parseHeader bytes ≠ .error .impossible := by
  intro h
  simp only [Literals.parseHeader] at h
  split at h
  · rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
    · exact Bits.Cursor.readUIntLE_ne _ _ hsub
    · split at h
      · exact pure_ne_impossible _ h
      · exact pure_ne_impossible _ h
  · simp [throw_eq_error, Bind.bind, Except.bind] at h

theorem Literals.decodeLiterals_ne
    (previousTable : Option Huffman.Table)
    (hprev : ∀ t, previousTable = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0)
    (bytes : ByteArray) :
    Literals.decodeLiterals previousTable bytes ≠
      .error .impossible := by
  intro h
  simp only [Literals.decodeLiterals] at h
  rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
  · exact Literals.parseHeader_ne bytes hsub
  · obtain ⟨header, cursor⟩ := p
    by_cases htype : (header.blockType == .raw || header.blockType == .rle) = true
    · rw [ite_eq_left htype] at h
      by_cases hraw : (header.blockType == .raw) = true
      · rw [ite_eq_left hraw] at h
        rcases bind_error_impossible_cases h with
          hsub | ⟨p, hsub, h⟩
        · exact Bits.Cursor.readBytes_ne _ _ hsub
        · cases h
      · rw [ite_eq_right hraw] at h
        rcases bind_error_impossible_cases h with
          hsub | ⟨p, hsub, h⟩
        · exact Bits.Cursor.readByte_ne _ hsub
        · cases h
    · rw [ite_eq_right htype] at h
      by_cases hzero : (header.compressedSize == 0) = true
      · simp only [hzero, ite_true, throw_eq_error, Bind.bind,
          Except.bind, Except.bind_error] at h
        cases h
      · rw [ite_eq_right hzero] at h
        by_cases hbtc : (header.blockType == .compressed) = true
        · rw [ite_eq_left hbtc] at h
          rcases bind_error_impossible_cases h with
            hsub | ⟨p, hsub, h⟩
          · exact Huffman.decodeHeader_ne _ _ hsub
          · obtain ⟨table, cursor'⟩ := p
            have hfacts := Huffman.decodeHeader_ok cursor
              Huffman.frameMaxCodeBits table cursor' hsub
            have hmax : table.maxNumBits ≤ 57 := by
              have h11 : Huffman.frameMaxCodeBits = 11 := rfl
              omega
            have hfacts' : table.maxNumBits ≤ 57 ∧
                table.entries.size = 2 ^ table.maxNumBits ∧
                ∀ i < table.entries.size,
                  ∃ e, table.entries[i]? = some e ∧
                    e.numBits ≠ 0 :=
              ⟨hmax, hfacts.2.1, hfacts.2.2⟩
            rcases bind_error_impossible_cases h with
              hsub | ⟨table_1, hsub, h⟩
            · exact pure_ne_impossible _ hsub
            · simp only [Except.bind_ok] at hsub
              cases hsub
              by_cases hover : cursor'.pos - header.headerSize >
                  header.compressedSize
              · rw [ite_eq_left hover] at h
                simp [throw_eq_error, Bind.bind, Except.bind] at h
              · rw [ite_eq_right hover] at h
                rcases bind_error_impossible_cases h with
                  hsub | ⟨p, hsub, h⟩
                · exact Bits.Cursor.readBytes_ne _ _ hsub
                · obtain ⟨streams, cursor''⟩ := p
                  by_cases hns : (header.numStreams == 1) = true
                  · rw [ite_eq_left hns] at h
                    rcases bind_error_impossible_cases h with
                      hsub | ⟨reader, hsub, h⟩
                    · exact Bits.BackwardBits.fromBytes_ne _ _ hsub
                    · rcases bind_error_impossible_cases h with
                        hds | ⟨pair, hds, h⟩
                      · exact Huffman.Table.decodeStream_ne table
                          hfacts'.2.1 hfacts'.2.2 _ _ hds
                      · obtain ⟨decoded, reader'⟩ := pair
                        rcases bind_error_impossible_cases h with
                          hp | ⟨literals, hp, h⟩
                        · exact pure_ne_impossible _ hp
                        · cases hp
                          by_cases hsz : decoded.size =
                            header.regeneratedSize
                          · have hcond : (decoded.size !=
                                header.regeneratedSize) = false := by
                              simp [hsz]
                            rw [hcond, if_neg
                              (show ¬((false : Bool) = true) by
                                decide)] at h
                            cases h
                          · exfalso
                            exact hsz (Huffman.Table.decodeStream_length
                              table hfacts'.2.1 hfacts'.2.2
                              reader header.regeneratedSize hds)
                  · rw [ite_eq_right hns] at h
                    rcases bind_error_impossible_cases h with
                      hsub | ⟨literals, hsub, h⟩
                    · exact Literals.decode4Streams_ne table
                        hfacts'.2.1 hfacts'.2.2 _ _ hsub
                    · by_cases hsz : literals.size =
                          header.regeneratedSize
                      · have hcond : (literals.size !=
                            header.regeneratedSize) = false := by
                          simp [hsz]
                        rw [hcond, if_neg
                          (show ¬((false : Bool) = true) by
                            decide)] at h
                        cases h
                      · exfalso
                        exact hsz (Literals.decode4Streams_length
                          table hfacts'.2.1 hfacts'.2.2
                          streams header.regeneratedSize hsub)
        · rw [ite_eq_right hbtc] at h
          cases hpre : previousTable with
          | none =>
            simp [hpre, throw_eq_error, Bind.bind, Except.bind] at h
          | some table =>
            have hfacts := hprev table hpre
            simp only [hpre] at h
            rcases bind_error_impossible_cases h with
              hsub | ⟨table_1, hsub, h⟩
            · exact pure_ne_impossible _ hsub
            · cases hsub
              by_cases hover : cursor.pos - header.headerSize >
                  header.compressedSize
              · rw [ite_eq_left hover] at h
                simp [throw_eq_error, Bind.bind, Except.bind] at h
              · rw [ite_eq_right hover] at h
                rcases bind_error_impossible_cases h with
                  hsub | ⟨p, hsub, h⟩
                · exact Bits.Cursor.readBytes_ne _ _ hsub
                · obtain ⟨streams, cursor''⟩ := p
                  by_cases hns : (header.numStreams == 1) = true
                  · rw [ite_eq_left hns] at h
                    rcases bind_error_impossible_cases h with
                      hsub | ⟨reader, hsub, h⟩
                    · exact Bits.BackwardBits.fromBytes_ne _ _ hsub
                    · rcases bind_error_impossible_cases h with
                        hds | ⟨pair, hds, h⟩
                      · exact Huffman.Table.decodeStream_ne table
                          hfacts.2.1 hfacts.2.2 _ _ hds
                      · obtain ⟨decoded, reader'⟩ := pair
                        rcases bind_error_impossible_cases h with
                          hp | ⟨literals, hp, h⟩
                        · exact pure_ne_impossible _ hp
                        · cases hp
                          by_cases hsz : decoded.size =
                            header.regeneratedSize
                          · have hcond : (decoded.size !=
                                header.regeneratedSize) = false := by
                              simp [hsz]
                            rw [hcond, if_neg
                              (show ¬((false : Bool) = true) by
                                decide)] at h
                            cases h
                          · exfalso
                            exact hsz (Huffman.Table.decodeStream_length
                              table hfacts.2.1 hfacts.2.2
                              reader header.regeneratedSize hds)
                  · rw [ite_eq_right hns] at h
                    rcases bind_error_impossible_cases h with
                      hsub | ⟨literals, hsub, h⟩
                    · exact Literals.decode4Streams_ne table
                        hfacts.2.1 hfacts.2.2 _ _ hsub
                    · by_cases hsz : literals.size =
                          header.regeneratedSize
                      · have hcond : (literals.size !=
                            header.regeneratedSize) = false := by
                          simp [hsz]
                        rw [hcond, if_neg
                          (show ¬((false : Bool) = true) by
                            decide)] at h
                        cases h
                      · exfalso
                        exact hsz (Literals.decode4Streams_length
                          table hfacts.2.1 hfacts.2.2 streams
                          header.regeneratedSize hsub)


/-- A successful literals decode carries forward a well-formed
Huffman table: the fresh table from the tree description when the
block type says so, otherwise the previous table, which was
well-formed by hypothesis. -/
theorem Literals.decodeLiterals_ok_table
    (previousTable : Option Huffman.Table)
    (hprev : ∀ t, previousTable = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0)
    (bytes : ByteArray)
    {literals : Array UInt8} {table' : Option Huffman.Table}
    {consumed : Nat}
    (h : Literals.decodeLiterals previousTable bytes =
      .ok (literals, table', consumed)) :
    ∀ t, table' = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0 := by
  intro t ht
  simp only [Literals.decodeLiterals] at h
  rcases bind_ok_cases h with ⟨p, hparse, h⟩
  obtain ⟨header, cursor⟩ := p
  by_cases htype : (header.blockType == .raw || header.blockType == .rle) = true
  · rw [ite_eq_left htype] at h
    by_cases hraw : (header.blockType == .raw) = true
    · rw [ite_eq_left hraw] at h
      rcases bind_ok_cases h with ⟨p, hrb, hp⟩
      cases hp
      exact hprev t ht
    · rw [ite_eq_right hraw] at h
      rcases bind_ok_cases h with ⟨p, hrb, hp⟩
      cases hp
      exact hprev t ht
  · rw [ite_eq_right htype] at h
    by_cases hzero : (header.compressedSize == 0) = true
    · simp only [hzero, ite_true, throw_eq_error, Bind.bind,
        Except.bind, Except.bind_error] at h
      cases h
    · rw [ite_eq_right hzero] at h
      by_cases hbtc : (header.blockType == .compressed) = true
      · rw [ite_eq_left hbtc] at h
        rcases bind_ok_cases h with ⟨p, hdecl, h⟩
        obtain ⟨table, cursor'⟩ := p
        have hfacts := Huffman.decodeHeader_ok cursor
          Huffman.frameMaxCodeBits table cursor' hdecl
        have hfresh : table.maxNumBits ≤ 57 ∧
            table.entries.size = 2 ^ table.maxNumBits ∧
            ∀ i < table.entries.size,
              ∃ e, table.entries[i]? = some e ∧ e.numBits ≠ 0 := by
          have h11 : Huffman.frameMaxCodeBits = 11 := rfl
          exact ⟨by omega, hfacts.2.1, hfacts.2.2⟩
        rcases bind_ok_cases h with ⟨table2, hp, h⟩
        cases hp
        by_cases hover : cursor'.pos - header.headerSize >
            header.compressedSize
        · rw [ite_eq_left hover] at h
          simp [throw_eq_error, Bind.bind, Except.bind] at h
        · rw [ite_eq_right hover] at h
          rcases bind_ok_cases h with ⟨p, hrb, h⟩
          obtain ⟨streams, cursor''⟩ := p
          by_cases hns : (header.numStreams == 1) = true
          · rw [ite_eq_left hns] at h
            rcases bind_ok_cases h with ⟨reader, _hfb, h⟩
            rcases bind_ok_cases h with ⟨p, hdec, h⟩
            rcases bind_ok_cases h with ⟨lits, hpure, hp⟩
            obtain ⟨decoded, reader'⟩ := p
            cases hpure
            by_cases hsz : decoded.size = header.regeneratedSize
            · have hcond : (decoded.size !=
                  header.regeneratedSize) = false := by simp [hsz]
              rw [hcond, if_neg (show ¬((false : Bool) = true) by
                decide)] at hp
              cases hp
              simp only [hbtc] at ht
              cases ht
              exact hfresh
            · exfalso
              exact hsz (Huffman.Table.decodeStream_length table
                hfresh.2.1 hfresh.2.2 reader
                header.regeneratedSize hdec)
          · rw [ite_eq_right hns] at h
            rcases bind_ok_cases h with ⟨lits, h4, hp⟩
            by_cases hsz : lits.size = header.regeneratedSize
            · have hcond : (lits.size !=
                  header.regeneratedSize) = false := by simp [hsz]
              rw [hcond, if_neg (show ¬((false : Bool) = true) by
                decide)] at hp
              cases hp
              simp only [hbtc] at ht
              cases ht
              exact hfresh
            · exfalso
              exact hsz (Literals.decode4Streams_length table
                hfresh.2.1 hfresh.2.2 streams
                header.regeneratedSize h4)
      · rw [ite_eq_right hbtc] at h
        cases hpre : previousTable with
        | none =>
          simp [hpre, throw_eq_error, Bind.bind, Except.bind] at h
        | some table =>
          simp only [hpre] at h
          rcases bind_ok_cases h with ⟨table2, hp, h⟩
          cases hp
          by_cases hover : cursor.pos - header.headerSize >
              header.compressedSize
          · rw [ite_eq_left hover] at h
            simp [throw_eq_error, Bind.bind, Except.bind] at h
          · rw [ite_eq_right hover] at h
            rcases bind_ok_cases h with ⟨p, hrb, h⟩
            obtain ⟨streams, cursor''⟩ := p
            by_cases hns : (header.numStreams == 1) = true
            · rw [ite_eq_left hns] at h
              rcases bind_ok_cases h with ⟨reader, _hfb, h⟩
              rcases bind_ok_cases h with ⟨p, hdec, h⟩
              rcases bind_ok_cases h with ⟨lits, hpure, hp⟩
              obtain ⟨decoded, reader'⟩ := p
              cases hpure
              have hfacts := hprev table hpre
              by_cases hsz : decoded.size = header.regeneratedSize
              · have hcond : (decoded.size !=
                    header.regeneratedSize) = false := by simp [hsz]
                rw [hcond, if_neg (show ¬((false : Bool) = true) by
                  decide)] at hp
                cases hp
                rw [if_neg hbtc] at ht
                cases ht
                exact hfacts
              · exfalso
                exact hsz (Huffman.Table.decodeStream_length table
                  hfacts.2.1 hfacts.2.2 reader
                  header.regeneratedSize hdec)
            · rw [ite_eq_right hns] at h
              rcases bind_ok_cases h with ⟨lits, h4, hp⟩
              have hfacts := hprev table hpre
              by_cases hsz : lits.size = header.regeneratedSize
              · have hcond : (lits.size !=
                    header.regeneratedSize) = false := by simp [hsz]
                rw [hcond, if_neg (show ¬((false : Bool) = true) by
                  decide)] at hp
                cases hp
                rw [if_neg hbtc] at ht
                cases ht
                exact hfacts
              · exfalso
                exact hsz (Literals.decode4Streams_length table
                  hfacts.2.1 hfacts.2.2 streams
                  header.regeneratedSize h4)

/-! ### Sequences -/

theorem Sequences.literalLengthCodeInfo_ne (code : Nat)
    (hcode : code < 36) :
    Sequences.literalLengthCodeInfo code ≠ .error .impossible := by
  have hsize : Sequences.literalLengthCodes.size = 36 := rfl
  obtain ⟨⟨baseline, bitCount⟩, hp⟩ :
      ∃ p, Sequences.literalLengthCodes[code]? = some p :=
    ⟨_, Array.getElem?_eq_getElem (by omega)⟩
  simp [Sequences.literalLengthCodeInfo, hp]

theorem Sequences.matchLengthCodeInfo_ne (code : Nat)
    (hcode : code < 53) :
    Sequences.matchLengthCodeInfo code ≠ .error .impossible := by
  have hsize : Sequences.matchLengthCodes.size = 53 := rfl
  obtain ⟨⟨baseline, bitCount⟩, hp⟩ :
      ∃ p, Sequences.matchLengthCodes[code]? = some p :=
    ⟨_, Array.getElem?_eq_getElem (by omega)⟩
  simp [Sequences.matchLengthCodeInfo, hp]

/-- A successful literal-length code lookup reads at most 16
extra bits (the largest `bitCount` in the code table). -/
theorem Sequences.literalLengthCodeInfo_ok_bitCount (code : Nat)
    {info : Sequences.CodeInfo}
    (h : Sequences.literalLengthCodeInfo code = .ok info) :
    info.bitCount ≤ 16 := by
  have hbound : ∀ p ∈ Sequences.literalLengthCodes, p.2 ≤ 16 := by
    decide
  unfold Sequences.literalLengthCodeInfo at h
  cases hp : Sequences.literalLengthCodes[code]? with
  | none =>
    rw [hp] at h
    cases h
  | some p =>
    obtain ⟨baseline, bitCount⟩ := p
    rw [hp] at h
    cases h
    exact hbound (baseline, bitCount) (by
      have hmem := Array.getElem?_eq_some_iff.mp hp
      rw [← hmem.2]
      exact Array.getElem_mem hmem.1)

/-- A successful match-length code lookup reads at most 16
extra bits. -/
theorem Sequences.matchLengthCodeInfo_ok_bitCount (code : Nat)
    {info : Sequences.CodeInfo}
    (h : Sequences.matchLengthCodeInfo code = .ok info) :
    info.bitCount ≤ 16 := by
  have hbound : ∀ p ∈ Sequences.matchLengthCodes, p.2 ≤ 16 := by
    decide
  unfold Sequences.matchLengthCodeInfo at h
  cases hp : Sequences.matchLengthCodes[code]? with
  | none =>
    rw [hp] at h
    cases h
  | some p =>
    obtain ⟨baseline, bitCount⟩ := p
    rw [hp] at h
    cases h
    exact hbound (baseline, bitCount) (by
      have hmem := Array.getElem?_eq_some_iff.mp hp
      rw [← hmem.2]
      exact Array.getElem_mem hmem.1)

theorem Sequences.resolveTable_ne
    (mode : Sequences.CompressionMode)
    (symbolType : Sequences.SymbolType) (prev : Option Fse.Table)
    (cursor : Bits.Cursor) :
    Sequences.resolveTable mode symbolType prev cursor ≠
      .error .impossible := by
  intro h
  match mode with
  | .predefined => exact pure_ne_impossible _ h
  | .rle =>
    simp only [Sequences.resolveTable] at h
    rcases bind_error_impossible_cases h with hsub | ⟨pb, hsub, h⟩
    · exact Bits.Cursor.readByte_ne _ hsub
    · by_cases hmax : pb.fst.toNat > symbolType.maxSymbol
      · simp [hmax, throw_eq_error, Bind.bind, Except.bind] at h
      · rw [ite_eq_right hmax] at h
        cases h
  | .fseCompressed =>
    simp only [Sequences.resolveTable] at h
    rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
    · exact Fse.decodeTable_ne _ _ _ hsub
    · rcases bind_error_impossible_cases h with hsub | ⟨cursor', hsub, h⟩
      · exact Bits.Cursor.skip_ne _ _ hsub
      · cases h
  | .repeat =>
    cases prev with
    | none => exact throw_ne_impossible (by decide) h
    | some table => exact pure_ne_impossible _ h

theorem Sequences.literalLength_predefined_wellFormedTable :
    Sequences.literalLengthSymbolType.WellFormedTable
      Fse.literalLengthPredefined := by
  have hok := Fse.buildTable_predefined_ok Fse.literalLengthFreqs 6
    (by decide) Fse.literalLengthPredefined_accuracyLog
  obtain ⟨entries, htab, hsize, hentries⟩ :=
    Fse.buildTable_ok _ _ _ hok
  have htab' : Fse.literalLengthPredefined =
      Fse.Table.normal 6 entries := htab
  refine ⟨?_, ?_⟩
  · rw [htab']
    exact ⟨by decide, hsize, fun i hi =>
      ⟨(hentries i hi).2.2.1, (hentries i hi).2.2.2⟩⟩
  · rw [htab']
    intro i hi
    exact (hentries i hi).1

theorem Sequences.matchLength_predefined_wellFormedTable :
    Sequences.matchLengthSymbolType.WellFormedTable
      Fse.matchLengthPredefined := by
  have hok := Fse.buildTable_predefined_ok Fse.matchLengthFreqs 6
    (by decide) Fse.matchLengthPredefined_accuracyLog
  obtain ⟨entries, htab, hsize, hentries⟩ :=
    Fse.buildTable_ok _ _ _ hok
  have htab' : Fse.matchLengthPredefined =
      Fse.Table.normal 6 entries := htab
  refine ⟨?_, ?_⟩
  · rw [htab']
    exact ⟨by decide, hsize, fun i hi =>
      ⟨(hentries i hi).2.2.1, (hentries i hi).2.2.2⟩⟩
  · rw [htab']
    intro i hi
    exact (hentries i hi).1

theorem Sequences.offset_predefined_wellFormedTable :
    Sequences.offsetSymbolType.WellFormedTable
      Fse.offsetPredefined := by
  have hok := Fse.buildTable_predefined_ok Fse.offsetFreqs 5
    (by decide) Fse.offsetPredefined_accuracyLog
  obtain ⟨entries, htab, hsize, hentries⟩ :=
    Fse.buildTable_ok _ _ _ hok
  have htab' : Fse.offsetPredefined =
      Fse.Table.normal 5 entries := htab
  refine ⟨?_, ?_⟩
  · rw [htab']
    exact ⟨by decide, hsize, fun i hi =>
      ⟨(hentries i hi).2.2.1, (hentries i hi).2.2.2⟩⟩
  · rw [htab']
    intro i hi
    exact Nat.lt_trans (hentries i hi).1 (by decide)

/-- A resolved table is well-formed for its symbol type: each
mode either reuses a checked table or builds a checked one. -/
theorem Sequences.resolveTable_ok
    (mode : Sequences.CompressionMode)
    (symbolType : Sequences.SymbolType) (prev : Option Fse.Table)
    (cursor : Bits.Cursor)
    (hpredef : symbolType.WellFormedTable symbolType.predefined)
    (hprev : ∀ t, prev = some t → symbolType.WellFormedTable t)
    (hacc : symbolType.maxAccuracyLog ≤ 57)
    (hpos : 0 < symbolType.numCodes)
    {table : Fse.Table} {cursor' : Bits.Cursor}
    (h : Sequences.resolveTable mode symbolType prev cursor =
      .ok (table, cursor')) :
    symbolType.WellFormedTable table := by
  match mode with
  | .predefined =>
    simp only [Sequences.resolveTable] at h
    cases h
    exact hpredef
  | .rle =>
    simp only [Sequences.resolveTable] at h
    rcases bind_ok_cases h with ⟨pb, hrb, h⟩
    obtain ⟨byte, cursor1⟩ := pb
    by_cases hmax : byte.toNat > symbolType.maxSymbol
    · rw [ite_eq_left hmax] at h
      simp [throw_eq_error, Bind.bind, Except.bind] at h
    · rw [ite_eq_right hmax] at h
      cases h
      refine ⟨?_, ?_⟩
      · show byte.toNat ≤ 255
        have hlt : byte.toNat < 2 ^ 8 := UInt8.toNat_lt byte
        omega
      · show byte.toNat < symbolType.numCodes
        have hms : symbolType.maxSymbol =
            symbolType.numCodes - 1 := rfl
        omega
  | .fseCompressed =>
    simp only [Sequences.resolveTable] at h
    rcases bind_ok_cases h with ⟨p, hdec, h⟩
    obtain ⟨table1, fwd⟩ := p
    rcases bind_ok_cases h with ⟨cursor2, hskip, h⟩
    cases h
    obtain ⟨log, entries, htab, hlog, hsize, hbounds⟩ :=
      Fse.decodeTable_ok _ _ _ hacc hdec
    refine ⟨?_, ?_⟩
    · rw [htab]
      exact ⟨hlog, hsize, fun i hi =>
        ⟨(hbounds i hi).1, (hbounds i hi).2.1⟩⟩
    · rw [htab]
      intro i hi
      have hle : entries[i].symbol ≤ symbolType.maxSymbol :=
        (hbounds i hi).2.2
      have hms : symbolType.maxSymbol =
          symbolType.numCodes - 1 := rfl
      omega
  | .repeat =>
    cases prev with
    | none =>
      simp only [Sequences.resolveTable] at h
      cases h
    | some table1 =>
      simp only [Sequences.resolveTable] at h
      cases h
      exact hprev _ rfl

theorem Fse.Entry.updateState_ne (entry : Fse.Entry)
    (r : Bits.BackwardBits) :
    Fse.Entry.updateState entry r ≠ .error .impossible := by
  unfold Fse.Entry.updateState
  by_cases h : r.remaining < entry.numBits <;> simp [h]

/-- A state update from a well-formed table's entry stays in
range: the new state is the entry's baseline plus a
`numBits`-bit value. -/
theorem Fse.Entry.updateState_ok_inRange (table : Fse.Table)
    (hwf : table.WellFormed) (state : Nat)
    (hstate : Fse.Table.StateInRange table state) (entry : Fse.Entry)
    (hentry : table.entry state = .ok entry)
    (r : Bits.BackwardBits) {state' : Nat}
    {r' : Bits.BackwardBits}
    (h : Fse.Entry.updateState entry r = .ok (state', r')) :
    Fse.Table.StateInRange table state' := by
  cases table with
  | rle symbol => trivial
  | normal log entries =>
    have hb := (Fse.Table.entry_ok_bounds
      (Fse.Table.normal log entries) hwf state hstate hentry).2
      log entries rfl
    unfold Fse.Entry.updateState at h
    by_cases hlt : r.remaining < entry.numBits
    · simp [hlt] at h
    · rw [ite_eq_right hlt] at h
      simp only [Except.ok.injEq, Prod.mk.injEq] at h
      have hvlt := Bits.BackwardBits.peekValue_lt r entry.numBits
      rw [← h.1]
      show entry.baseline + r.peekValue entry.numBits < entries.size
      omega

theorem Sequences.decodeSequences_ne
    (literalLengthTable offsetTable matchLengthTable : Fse.Table)
    (hll : Sequences.literalLengthSymbolType.WellFormedTable
      literalLengthTable)
    (hoff : Sequences.offsetSymbolType.WellFormedTable offsetTable)
    (hml : Sequences.matchLengthSymbolType.WellFormedTable
      matchLengthTable)
    (r : Bits.BackwardBits) (sequenceCount : Nat) :
    Sequences.decodeSequences literalLengthTable offsetTable
        matchLengthTable r sequenceCount ≠ .error .impossible := by
  intro h
  simp only [Sequences.decodeSequences] at h
  rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
  · exact Fse.Table.initState_ne _ hll.1 _ hsub
  · obtain ⟨llState0, r1⟩ := p
    have hr_ll0 : Fse.Table.StateInRange literalLengthTable
        llState0 :=
      Fse.Table.initState_ok_inRange _ hll.1 _ hsub
    rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
    · exact Fse.Table.initState_ne _ hoff.1 _ hsub
    · obtain ⟨offState0, r2⟩ := p
      have hr_off0 : Fse.Table.StateInRange offsetTable
          offState0 :=
        Fse.Table.initState_ok_inRange _ hoff.1 _ hsub
      rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
      · exact Fse.Table.initState_ne _ hml.1 _ hsub
      · obtain ⟨mlState0, r3⟩ := p
        have hr_ml0 : Fse.Table.StateInRange matchLengthTable
            mlState0 :=
          Fse.Table.initState_ok_inRange _ hml.1 _ hsub
        have hloop := forIn_preserves_ne
          (init := (llState0, offState0, mlState0, r3,
            Array.mkEmpty sequenceCount))
          (xs := List.range sequenceCount)
          (P := fun (xs : List Nat)
              (st : Nat × Nat × Nat × Bits.BackwardBits ×
                Array Sequences.Sequence) =>
            Fse.Table.StateInRange literalLengthTable st.1 ∧
              Fse.Table.StateInRange offsetTable st.2.1 ∧
              Fse.Table.StateInRange matchLengthTable st.2.2.1)
          (step := fun i st =>
            literalLengthTable.entry st.1 >>= fun llEntry =>
            offsetTable.entry st.2.1 >>= fun offEntry =>
            matchLengthTable.entry st.2.2.1 >>= fun mlEntry =>
            Sequences.literalLengthCodeInfo llEntry.symbol >>=
              fun llInfo =>
            Sequences.matchLengthCodeInfo mlEntry.symbol >>=
              fun mlInfo =>
            st.2.2.2.1.readValue offEntry.symbol >>= fun offRes =>
            offRes.2.readValue mlInfo.bitCount >>= fun mlRes =>
            mlRes.2.readValue llInfo.bitCount >>= fun llRes =>
            (if i + 1 < sequenceCount then
              llEntry.updateState llRes.2 >>= fun llNext =>
              mlEntry.updateState llNext.2 >>= fun mlNext =>
              offEntry.updateState mlNext.2 >>= fun offNext =>
              pure (ForInStep.yield (llNext.1, offNext.1, mlNext.1,
                offNext.2, st.2.2.2.2.push
                  { literalLength := llInfo.baseline + llRes.1,
                    offsetValue :=
                      (1 <<< offEntry.symbol) + offRes.1,
                    matchLength := mlInfo.baseline + mlRes.1 }))
            else
              pure (ForInStep.yield (st.1, st.2.1, st.2.2.1,
                llRes.2, st.2.2.2.2.push
                  { literalLength := llInfo.baseline + llRes.1,
                    offsetValue :=
                      (1 <<< offEntry.symbol) + offRes.1,
                    matchLength := mlInfo.baseline + mlRes.1 }))))
          (by
            intro i as st hP
            obtain ⟨llState, offState, mlState, rd, seqs⟩ := st
            obtain ⟨hrll, hroff, hrml⟩ := hP
            refine ⟨?_, ?_, ?_⟩
            · intro hstep
              rcases bind_error_impossible_cases hstep with
                hsub | ⟨llEntry, hell, hstep⟩
              · exact Fse.Table.entry_ne _ hll.1 _ hrll hsub
              · have hsym_ll : llEntry.symbol < 36 :=
                  Sequences.SymbolType.entry_ok_symbol _ _ hll _
                    hrll hell
                rcases bind_error_impossible_cases hstep with
                  hsub | ⟨offEntry, heoff, hstep⟩
                · exact Fse.Table.entry_ne _ hoff.1 _ hroff hsub
                · have hsym_off : offEntry.symbol < 32 :=
                    Sequences.SymbolType.entry_ok_symbol _ _ hoff _
                      hroff heoff
                  rcases bind_error_impossible_cases hstep with
                    hsub | ⟨mlEntry, heml, hstep⟩
                  · exact Fse.Table.entry_ne _ hml.1 _ hrml hsub
                  · have hsym_ml : mlEntry.symbol < 53 :=
                      Sequences.SymbolType.entry_ok_symbol _ _ hml _
                        hrml heml
                    rcases bind_error_impossible_cases hstep with
                      hsub | ⟨llInfo, hllinfo, hstep⟩
                    · exact Sequences.literalLengthCodeInfo_ne _
                        hsym_ll hsub
                    · rcases bind_error_impossible_cases hstep with
                        hsub | ⟨mlInfo, hmlinfo, hstep⟩
                      · exact Sequences.matchLengthCodeInfo_ne _
                          hsym_ml hsub
                      · rcases bind_error_impossible_cases hstep with
                          hsub | ⟨offExtra, hsub, hstep⟩
                        · exact Bits.BackwardBits.readValue_ne _ _
                            hsub
                        · rcases bind_error_impossible_cases hstep with
                            hsub | ⟨mlExtra, hsub, hstep⟩
                          · exact Bits.BackwardBits.readValue_ne _ _
                              hsub
                          · rcases bind_error_impossible_cases hstep with
                              hsub | ⟨llExtra, hsub, hstep⟩
                            · exact Bits.BackwardBits.readValue_ne _ _
                                hsub
                            · by_cases hfin : i + 1 < sequenceCount
                              · rw [if_pos hfin] at hstep
                                rcases bind_error_impossible_cases
                                    hstep with
                                  hsub | ⟨p, hsub, hstep⟩
                                · exact Fse.Entry.updateState_ne _
                                    _ hsub
                                · rcases bind_error_impossible_cases
                                      hstep with
                                    hsub | ⟨p, hsub, hstep⟩
                                  · exact Fse.Entry.updateState_ne _
                                      _ hsub
                                  · rcases bind_error_impossible_cases
                                        hstep with
                                      hsub | ⟨p, hsub, hstep⟩
                                    · exact Fse.Entry.updateState_ne _
                                        _ hsub
                                    · cases hstep
                              · rw [if_neg hfin] at hstep
                                cases hstep
            · intro b' hb'
              rcases bind_ok_cases hb' with ⟨llEntry, hell, hb'⟩
              rcases bind_ok_cases hb' with ⟨offEntry, heoff, hb'⟩
              rcases bind_ok_cases hb' with ⟨mlEntry, heml, hb'⟩
              rcases bind_ok_cases hb' with ⟨llInfo, hllinfo, hb'⟩
              rcases bind_ok_cases hb' with ⟨mlInfo, hmlinfo, hb'⟩
              rcases bind_ok_cases hb' with ⟨offExtra, hoffx, hb'⟩
              rcases bind_ok_cases hb' with ⟨mlExtra, hmlx, hb'⟩
              rcases bind_ok_cases hb' with ⟨llExtra, hllx, hb'⟩
              by_cases hfin : i + 1 < sequenceCount
              · rw [if_pos hfin] at hb'
                rcases bind_ok_cases hb' with ⟨q, hu_ll, hb'⟩
                obtain ⟨llNext, rA⟩ := q
                rcases bind_ok_cases hb' with ⟨q, hu_ml, hb'⟩
                obtain ⟨mlNext, rB⟩ := q
                rcases bind_ok_cases hb' with ⟨q, hu_off, hb'⟩
                obtain ⟨offNext, rC⟩ := q
                cases hb'
                refine ⟨?_, ?_, ?_⟩
                · exact Fse.Entry.updateState_ok_inRange _ hll.1 _
                    hrll _ hell _ hu_ll
                · exact Fse.Entry.updateState_ok_inRange _ hoff.1 _
                    hroff _ heoff _ hu_off
                · exact Fse.Entry.updateState_ok_inRange _ hml.1 _
                    hrml _ heml _ hu_ml
              · rw [if_neg hfin] at hb'
                cases hb'
                exact ⟨hrll, hroff, hrml⟩
            · intro b' hb'
              rcases bind_ok_cases hb' with ⟨llEntry, hell, hb'⟩
              rcases bind_ok_cases hb' with ⟨offEntry, heoff, hb'⟩
              rcases bind_ok_cases hb' with ⟨mlEntry, heml, hb'⟩
              rcases bind_ok_cases hb' with ⟨llInfo, hllinfo, hb'⟩
              rcases bind_ok_cases hb' with ⟨mlInfo, hmlinfo, hb'⟩
              rcases bind_ok_cases hb' with ⟨offExtra, hoffx, hb'⟩
              rcases bind_ok_cases hb' with ⟨mlExtra, hmlx, hb'⟩
              rcases bind_ok_cases hb' with ⟨llExtra, hllx, hb'⟩
              by_cases hfin : i + 1 < sequenceCount
              · rw [if_pos hfin] at hb'
                rcases bind_ok_cases hb' with ⟨q, hu_ll, hb'⟩
                rcases bind_ok_cases hb' with ⟨q, hu_ml, hb'⟩
                rcases bind_ok_cases hb' with ⟨q, hu_off, hb'⟩
                cases hb'
              · rw [if_neg hfin] at hb'
                cases hb')
          ⟨hr_ll0, hr_off0, hr_ml0⟩
        rcases bind_error_impossible_cases h with
          hsub | ⟨st, hsub, h⟩
        · simp only [Std.Legacy.Range.forIn_eq_forIn_range'] at hsub
          dsimp only [Std.Legacy.Range.size] at hsub
          simp only [Nat.sub_zero, Nat.add_sub_cancel, Nat.div_one,
            ← List.range_eq_range'] at hsub
          exact hloop.1 hsub
        · split at h
          · simp [throw_eq_error, Bind.bind, Except.bind] at h
          · cases h


theorem Sequences.decodeSequencesSection_ne
    (prev : Option Sequences.Tables)
    (hprev : ∀ tables, prev = some tables → tables.WellFormed)
    (bytes : ByteArray) :
    Sequences.decodeSequencesSection prev bytes ≠
      .error .impossible := by
  intro h
  have hprevLL : ∀ t, (match prev with
        | some tables => (some tables.literalLength,
            some tables.offset, some tables.matchLength)
        | none => (none, none, none)).1 = some t →
      Sequences.literalLengthSymbolType.WellFormedTable t := by
    intro t ht
    cases prev with
    | none =>
      dsimp only at ht
      cases ht
    | some tables =>
      dsimp only at ht
      have hte : tables.literalLength = t := Option.some.inj ht
      subst hte
      exact (hprev tables rfl).1
  have hprevOff : ∀ t, (match prev with
        | some tables => (some tables.literalLength,
            some tables.offset, some tables.matchLength)
        | none => (none, none, none)).2.1 = some t →
      Sequences.offsetSymbolType.WellFormedTable t := by
    intro t ht
    cases prev with
    | none =>
      dsimp only at ht
      cases ht
    | some tables =>
      dsimp only at ht
      have hte : tables.offset = t := Option.some.inj ht
      subst hte
      exact (hprev tables rfl).2.1
  have hprevML : ∀ t, (match prev with
        | some tables => (some tables.literalLength,
            some tables.offset, some tables.matchLength)
        | none => (none, none, none)).2.2 = some t →
      Sequences.matchLengthSymbolType.WellFormedTable t := by
    intro t ht
    cases prev with
    | none =>
      dsimp only at ht
      cases ht
    | some tables =>
      dsimp only at ht
      have hte : tables.matchLength = t := Option.some.inj ht
      subst hte
      exact (hprev tables rfl).2.2
  simp only [Sequences.decodeSequencesSection] at h
  rcases bind_error_impossible_cases h with hsub | ⟨pb, hsub, h⟩
  · exact Bits.Cursor.readByte_ne _ hsub
  · by_cases h1 : pb.fst.toNat < 128
    · simp only [h1, ite_true] at h
      rcases bind_error_impossible_cases h with hsub | ⟨pc, hsub, h⟩
      · cases hsub
      · by_cases hzero : (pc.fst == 0) = true
        · simp only [hzero, ite_true] at h
          by_cases hatEnd : pc.snd.atEnd = true
          · simp only [hatEnd, ite_true] at h
            cases h
          · simp [hatEnd, throw_eq_error, Bind.bind, Except.bind] at h
        · rw [ite_eq_right hzero] at h
          rcases bind_error_impossible_cases h with hsub | ⟨pm, hsub, h⟩
          · exact Bits.Cursor.readByte_ne _ hsub
          · by_cases hres : ((Bits.bitField pm.fst.toNat 0 2) != 0) = true
            · simp [hres, throw_eq_error, Bind.bind, Except.bind] at h
            · rw [ite_eq_right hres] at h
              rcases bind_error_impossible_cases h with hsub | ⟨pt1, hsub, h⟩
              · exact Sequences.resolveTable_ne _ _ _ _ hsub
              have hll : Sequences.literalLengthSymbolType.WellFormedTable pt1.1 :=
                Sequences.resolveTable_ok _ _ _ _
                  Sequences.literalLength_predefined_wellFormedTable hprevLL
                  (by decide) (by decide) hsub
              · rcases bind_error_impossible_cases h with hsub | ⟨pt2, hsub, h⟩
                · exact Sequences.resolveTable_ne _ _ _ _ hsub
                have hoff : Sequences.offsetSymbolType.WellFormedTable pt2.1 :=
                  Sequences.resolveTable_ok _ _ _ _
                    Sequences.offset_predefined_wellFormedTable hprevOff
                    (by decide) (by decide) hsub
                · rcases bind_error_impossible_cases h with hsub | ⟨pt3, hsub, h⟩
                  · exact Sequences.resolveTable_ne _ _ _ _ hsub
                  have hml : Sequences.matchLengthSymbolType.WellFormedTable pt3.1 :=
                    Sequences.resolveTable_ok _ _ _ _
                      Sequences.matchLength_predefined_wellFormedTable hprevML
                      (by decide) (by decide) hsub
                  · rcases bind_error_impossible_cases h with hsub | ⟨rd, hsub, h⟩
                    · exact Bits.BackwardBits.fromBytes_ne _ _ hsub
                    · rcases bind_error_impossible_cases h with hsub | ⟨seqs, hsub, h⟩
                      · exact Sequences.decodeSequences_ne _ _ _ hll hoff hml _ _ hsub
                      · cases h
    · rw [ite_eq_right h1] at h
      by_cases h2 : pb.fst.toNat < 255
      · simp only [h2, ite_true] at h
        rcases bind_error_impossible_cases h with hsub | ⟨pb2, hsub, h⟩
        · exact Bits.Cursor.readByte_ne _ hsub
        · rcases bind_error_impossible_cases h with hsub | ⟨pc, hsub, h⟩
          · cases hsub
          · by_cases hzero : (pc.fst == 0) = true
            · simp only [hzero, ite_true] at h
              by_cases hatEnd : pc.snd.atEnd = true
              · simp only [hatEnd, ite_true] at h
                cases h
              · simp [hatEnd, throw_eq_error, Bind.bind, Except.bind] at h
            · rw [ite_eq_right hzero] at h
              rcases bind_error_impossible_cases h with hsub | ⟨pm, hsub, h⟩
              · exact Bits.Cursor.readByte_ne _ hsub
              · by_cases hres : ((Bits.bitField pm.fst.toNat 0 2) != 0) = true
                · simp [hres, throw_eq_error, Bind.bind, Except.bind] at h
                · rw [ite_eq_right hres] at h
                  rcases bind_error_impossible_cases h with hsub | ⟨pt1, hsub, h⟩
                  · exact Sequences.resolveTable_ne _ _ _ _ hsub
                  have hll : Sequences.literalLengthSymbolType.WellFormedTable pt1.1 :=
                    Sequences.resolveTable_ok _ _ _ _
                      Sequences.literalLength_predefined_wellFormedTable hprevLL
                      (by decide) (by decide) hsub
                  · rcases bind_error_impossible_cases h with hsub | ⟨pt2, hsub, h⟩
                    · exact Sequences.resolveTable_ne _ _ _ _ hsub
                    have hoff : Sequences.offsetSymbolType.WellFormedTable pt2.1 :=
                      Sequences.resolveTable_ok _ _ _ _
                        Sequences.offset_predefined_wellFormedTable hprevOff
                        (by decide) (by decide) hsub
                    · rcases bind_error_impossible_cases h with hsub | ⟨pt3, hsub, h⟩
                      · exact Sequences.resolveTable_ne _ _ _ _ hsub
                      have hml : Sequences.matchLengthSymbolType.WellFormedTable pt3.1 :=
                        Sequences.resolveTable_ok _ _ _ _
                          Sequences.matchLength_predefined_wellFormedTable hprevML
                          (by decide) (by decide) hsub
                      · rcases bind_error_impossible_cases h with hsub | ⟨rd, hsub, h⟩
                        · exact Bits.BackwardBits.fromBytes_ne _ _ hsub
                        · rcases bind_error_impossible_cases h with hsub | ⟨seqs, hsub, h⟩
                          · exact Sequences.decodeSequences_ne _ _ _ hll hoff hml _ _ hsub
                          · cases h
      · rw [ite_eq_right h2] at h
        rcases bind_error_impossible_cases h with hsub | ⟨pb2, hsub, h⟩
        · exact Bits.Cursor.readByte_ne _ hsub
        · rcases bind_error_impossible_cases h with hsub | ⟨pb3, hsub, h⟩
          · exact Bits.Cursor.readByte_ne _ hsub
          · rcases bind_error_impossible_cases h with hsub | ⟨pc, hsub, h⟩
            · cases hsub
            · by_cases hzero : (pc.fst == 0) = true
              · simp only [hzero, ite_true] at h
                by_cases hatEnd : pc.snd.atEnd = true
                · simp only [hatEnd, ite_true] at h
                  cases h
                · simp [hatEnd, throw_eq_error, Bind.bind, Except.bind] at h
              · rw [ite_eq_right hzero] at h
                rcases bind_error_impossible_cases h with hsub | ⟨pm, hsub, h⟩
                · exact Bits.Cursor.readByte_ne _ hsub
                · by_cases hres : ((Bits.bitField pm.fst.toNat 0 2) != 0) = true
                  · simp [hres, throw_eq_error, Bind.bind, Except.bind] at h
                  · rw [ite_eq_right hres] at h
                    rcases bind_error_impossible_cases h with hsub | ⟨pt1, hsub, h⟩
                    · exact Sequences.resolveTable_ne _ _ _ _ hsub
                    have hll : Sequences.literalLengthSymbolType.WellFormedTable pt1.1 :=
                      Sequences.resolveTable_ok _ _ _ _
                        Sequences.literalLength_predefined_wellFormedTable hprevLL
                        (by decide) (by decide) hsub
                    · rcases bind_error_impossible_cases h with hsub | ⟨pt2, hsub, h⟩
                      · exact Sequences.resolveTable_ne _ _ _ _ hsub
                      have hoff : Sequences.offsetSymbolType.WellFormedTable pt2.1 :=
                        Sequences.resolveTable_ok _ _ _ _
                          Sequences.offset_predefined_wellFormedTable hprevOff
                          (by decide) (by decide) hsub
                      · rcases bind_error_impossible_cases h with hsub | ⟨pt3, hsub, h⟩
                        · exact Sequences.resolveTable_ne _ _ _ _ hsub
                        have hml : Sequences.matchLengthSymbolType.WellFormedTable pt3.1 :=
                          Sequences.resolveTable_ok _ _ _ _
                            Sequences.matchLength_predefined_wellFormedTable hprevML
                            (by decide) (by decide) hsub
                        · rcases bind_error_impossible_cases h with hsub | ⟨rd, hsub, h⟩
                          · exact Bits.BackwardBits.fromBytes_ne _ _ hsub
                          · rcases bind_error_impossible_cases h with hsub | ⟨seqs, hsub, h⟩
                            · exact Sequences.decodeSequences_ne _ _ _ hll hoff hml _ _ hsub
                            · cases h

/-- Tables returned by a sequences section are well-formed:
each is either the carried table or a freshly resolved one. -/
theorem Sequences.decodeSequencesSection_ok
    (prev : Option Sequences.Tables)
    (hprev : ∀ tables, prev = some tables → tables.WellFormed)
    (bytes : ByteArray) {seqs : Array Sequences.Sequence}
    {tables : Option Sequences.Tables}
    (h : Sequences.decodeSequencesSection prev bytes =
      .ok (seqs, tables)) :
    ∀ t, tables = some t → t.WellFormed := by
  have hprevLL : ∀ t, (match prev with
        | some tables => (some tables.literalLength,
            some tables.offset, some tables.matchLength)
        | none => (none, none, none)).1 = some t →
      Sequences.literalLengthSymbolType.WellFormedTable t := by
    intro t ht
    cases prev with
    | none =>
      dsimp only at ht
      cases ht
    | some tables =>
      dsimp only at ht
      have hte : tables.literalLength = t := Option.some.inj ht
      subst hte
      exact (hprev tables rfl).1
  have hprevOff : ∀ t, (match prev with
        | some tables => (some tables.literalLength,
            some tables.offset, some tables.matchLength)
        | none => (none, none, none)).2.1 = some t →
      Sequences.offsetSymbolType.WellFormedTable t := by
    intro t ht
    cases prev with
    | none =>
      dsimp only at ht
      cases ht
    | some tables =>
      dsimp only at ht
      have hte : tables.offset = t := Option.some.inj ht
      subst hte
      exact (hprev tables rfl).2.1
  have hprevML : ∀ t, (match prev with
        | some tables => (some tables.literalLength,
            some tables.offset, some tables.matchLength)
        | none => (none, none, none)).2.2 = some t →
      Sequences.matchLengthSymbolType.WellFormedTable t := by
    intro t ht
    cases prev with
    | none =>
      dsimp only at ht
      cases ht
    | some tables =>
      dsimp only at ht
      have hte : tables.matchLength = t := Option.some.inj ht
      subst hte
      exact (hprev tables rfl).2.2
  simp only [Sequences.decodeSequencesSection] at h
  rcases bind_ok_cases h with ⟨pb, hsub, h⟩
  by_cases h1 : pb.fst.toNat < 128
  · simp only [h1, ite_true] at h
    rcases bind_ok_cases h with ⟨pc, hsub, h⟩
    by_cases hzero : (pc.fst == 0) = true
    · simp only [hzero, ite_true] at h
      by_cases hatEnd : pc.snd.atEnd = true
      · simp only [hatEnd, ite_true] at h
        cases h
        exact hprev
      · simp [hatEnd, throw_eq_error, Bind.bind, Except.bind] at h
    · rw [ite_eq_right hzero] at h
      rcases bind_ok_cases h with ⟨pm, hsub, h⟩
      by_cases hres : ((Bits.bitField pm.fst.toNat 0 2) != 0) = true
      · simp [hres, throw_eq_error, Bind.bind, Except.bind] at h
      · rw [ite_eq_right hres] at h
        rcases bind_ok_cases h with ⟨pt1, hsub, h⟩
        have hll : Sequences.literalLengthSymbolType.WellFormedTable
            pt1.1 :=
          Sequences.resolveTable_ok _ _ _ _
            Sequences.literalLength_predefined_wellFormedTable
            hprevLL (by decide) (by decide) hsub
        rcases bind_ok_cases h with ⟨pt2, hsub, h⟩
        have hoff : Sequences.offsetSymbolType.WellFormedTable
            pt2.1 :=
          Sequences.resolveTable_ok _ _ _ _
            Sequences.offset_predefined_wellFormedTable hprevOff
            (by decide) (by decide) hsub
        rcases bind_ok_cases h with ⟨pt3, hsub, h⟩
        have hml : Sequences.matchLengthSymbolType.WellFormedTable
            pt3.1 :=
          Sequences.resolveTable_ok _ _ _ _
            Sequences.matchLength_predefined_wellFormedTable
            hprevML (by decide) (by decide) hsub
        rcases bind_ok_cases h with ⟨rd, hsub, h⟩
        rcases bind_ok_cases h with ⟨seqs', hsub, h⟩
        cases h
        intro t ht
        have ht1 : (⟨pt1.1, pt2.1, pt3.1⟩ : Sequences.Tables) = t :=
          Option.some.inj ht
        subst ht1
        exact ⟨hll, hoff, hml⟩
  · rw [ite_eq_right h1] at h
    by_cases h2 : pb.fst.toNat < 255
    · simp only [h2, ite_true] at h
      rcases bind_ok_cases h with ⟨pb2, hsub, h⟩
      rcases bind_ok_cases h with ⟨pc, hsub, h⟩
      by_cases hzero : (pc.fst == 0) = true
      · simp only [hzero, ite_true] at h
        by_cases hatEnd : pc.snd.atEnd = true
        · simp only [hatEnd, ite_true] at h
          cases h
          exact hprev
        · simp [hatEnd, throw_eq_error, Bind.bind, Except.bind] at h
      · rw [ite_eq_right hzero] at h
        rcases bind_ok_cases h with ⟨pm, hsub, h⟩
        by_cases hres : ((Bits.bitField pm.fst.toNat 0 2) != 0) = true
        · simp [hres, throw_eq_error, Bind.bind, Except.bind] at h
        · rw [ite_eq_right hres] at h
          rcases bind_ok_cases h with ⟨pt1, hsub, h⟩
          have hll :
              Sequences.literalLengthSymbolType.WellFormedTable
                pt1.1 :=
            Sequences.resolveTable_ok _ _ _ _
              Sequences.literalLength_predefined_wellFormedTable
              hprevLL (by decide) (by decide) hsub
          rcases bind_ok_cases h with ⟨pt2, hsub, h⟩
          have hoff : Sequences.offsetSymbolType.WellFormedTable
              pt2.1 :=
            Sequences.resolveTable_ok _ _ _ _
              Sequences.offset_predefined_wellFormedTable hprevOff
              (by decide) (by decide) hsub
          rcases bind_ok_cases h with ⟨pt3, hsub, h⟩
          have hml :
              Sequences.matchLengthSymbolType.WellFormedTable
                pt3.1 :=
            Sequences.resolveTable_ok _ _ _ _
              Sequences.matchLength_predefined_wellFormedTable
              hprevML (by decide) (by decide) hsub
          rcases bind_ok_cases h with ⟨rd, hsub, h⟩
          rcases bind_ok_cases h with ⟨seqs', hsub, h⟩
          cases h
          intro t ht
          have ht1 : (⟨pt1.1, pt2.1, pt3.1⟩ : Sequences.Tables) = t :=
            Option.some.inj ht
          subst ht1
          exact ⟨hll, hoff, hml⟩
    · rw [ite_eq_right h2] at h
      rcases bind_ok_cases h with ⟨pb2, hsub, h⟩
      rcases bind_ok_cases h with ⟨pb3, hsub, h⟩
      rcases bind_ok_cases h with ⟨pc, hsub, h⟩
      by_cases hzero : (pc.fst == 0) = true
      · simp only [hzero, ite_true] at h
        by_cases hatEnd : pc.snd.atEnd = true
        · simp only [hatEnd, ite_true] at h
          cases h
          exact hprev
        · simp [hatEnd, throw_eq_error, Bind.bind, Except.bind] at h
      · rw [ite_eq_right hzero] at h
        rcases bind_ok_cases h with ⟨pm, hsub, h⟩
        by_cases hres : ((Bits.bitField pm.fst.toNat 0 2) != 0) = true
        · simp [hres, throw_eq_error, Bind.bind, Except.bind] at h
        · rw [ite_eq_right hres] at h
          rcases bind_ok_cases h with ⟨pt1, hsub, h⟩
          have hll :
              Sequences.literalLengthSymbolType.WellFormedTable
                pt1.1 :=
            Sequences.resolveTable_ok _ _ _ _
              Sequences.literalLength_predefined_wellFormedTable
              hprevLL (by decide) (by decide) hsub
          rcases bind_ok_cases h with ⟨pt2, hsub, h⟩
          have hoff : Sequences.offsetSymbolType.WellFormedTable
              pt2.1 :=
            Sequences.resolveTable_ok _ _ _ _
              Sequences.offset_predefined_wellFormedTable hprevOff
              (by decide) (by decide) hsub
          rcases bind_ok_cases h with ⟨pt3, hsub, h⟩
          have hml :
              Sequences.matchLengthSymbolType.WellFormedTable
                pt3.1 :=
            Sequences.resolveTable_ok _ _ _ _
              Sequences.matchLength_predefined_wellFormedTable
              hprevML (by decide) (by decide) hsub
          rcases bind_ok_cases h with ⟨rd, hsub, h⟩
          rcases bind_ok_cases h with ⟨seqs', hsub, h⟩
          cases h
          intro t ht
          have ht1 : (⟨pt1.1, pt2.1, pt3.1⟩ : Sequences.Tables) = t :=
            Option.some.inj ht
          subst ht1
          exact ⟨hll, hoff, hml⟩

/-! ### Block -/

theorem Block.decodeCompressedBlock_ne (ctx : Block.Ctx)
    (hctx : ∀ t, ctx.huffmanTable = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0)
    (hseq : ∀ tables, ctx.seqTables = some tables →
      tables.WellFormed)
    (output : ByteArray) (content : ByteArray) :
    Block.decodeCompressedBlock ctx output content ≠
      .error .impossible := by
  intro h
  simp only [Block.decodeCompressedBlock] at h
  rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
  · exact Literals.decodeLiterals_ne _ hctx _ hsub
  · rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
    · exact Sequences.decodeSequencesSection_ne _ hseq _ hsub
    · rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
      · exact Execution.executeSequences_ne hsub
      · cases h

/-- A successful compressed block carries a well-formed Huffman
table forward. -/
theorem Block.decodeCompressedBlock_ok (ctx : Block.Ctx)
    (hctx : ∀ t, ctx.huffmanTable = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0)
    (hseq : ∀ tables, ctx.seqTables = some tables →
      tables.WellFormed)
    (output : ByteArray) (content : ByteArray)
    {blockOut : Array UInt8} {ctx' : Block.Ctx}
    (h : Block.decodeCompressedBlock ctx output content =
      .ok (blockOut, ctx')) :
    (∀ t, ctx'.huffmanTable = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0) ∧
      (∀ tables, ctx'.seqTables = some tables →
        tables.WellFormed) := by
  simp only [Block.decodeCompressedBlock] at h
  rcases bind_ok_cases h with ⟨p, hlit, h⟩
  obtain ⟨literals, table', litConsumed⟩ := p
  rcases bind_ok_cases h with ⟨p, hseqEq, h⟩
  obtain ⟨seqs, seqTables'⟩ := p
  rcases bind_ok_cases h with ⟨p, _hexec, hp⟩
  cases hp
  refine ⟨Literals.decodeLiterals_ok_table ctx.huffmanTable hctx
    content hlit, ?_⟩
  intro tables ht
  exact Sequences.decodeSequencesSection_ok ctx.seqTables hseq _
    hseqEq tables ht

/-- Parsing a block never returns `impossible`: its failures are
the header read, the size checks, and the content reads. -/
theorem Block.parseBlock_ne (blockMax : Nat) (cursor : Bits.Cursor) :
    Block.parseBlock blockMax cursor ≠ .error .impossible := by
  intro h
  simp only [Block.parseBlock] at h
  rcases bind_error_impossible_cases h with hsub | ⟨bh, hsub, h⟩
  · exact Bits.Cursor.readUIntLE_ne _ _ hsub
  · by_cases ht : (Bits.bitField bh.fst 1 2) = 0
    · have htype : Block.BlockType.ofNat (Bits.bitField bh.fst 1 2) =
          .raw := by rw [ht]; decide
      simp only [htype] at h
      split at h
      · simp [throw_eq_error, Bind.bind, Except.bind] at h
      · rcases bind_error_impossible_cases h with
          hsub | ⟨p, hsub, h⟩
        · exact Bits.Cursor.readBytes_ne _ _ hsub
        · cases h
    · by_cases ht : (Bits.bitField bh.fst 1 2) = 1
      · have htype : Block.BlockType.ofNat (Bits.bitField bh.fst 1 2) =
            .rle := by rw [ht]; decide
        simp only [htype] at h
        split at h
        · simp [throw_eq_error, Bind.bind, Except.bind] at h
        · rcases bind_error_impossible_cases h with
            hsub | ⟨p, hsub, h⟩
          · exact Bits.Cursor.readByte_ne _ hsub
          · cases h
      · by_cases ht : (Bits.bitField bh.fst 1 2) = 2
        · have htype : Block.BlockType.ofNat (Bits.bitField bh.fst 1 2) =
              .compressed := by rw [ht]; decide
          simp only [htype] at h
          split at h
          · simp [throw_eq_error, Bind.bind, Except.bind] at h
          · rcases bind_error_impossible_cases h with
              hsub | ⟨p, hsub, h⟩
            · exact Bits.Cursor.readBytes_ne _ _ hsub
            · cases h
        · have hle : (Bits.bitField bh.fst 1 2) ≤ 3 :=
            Nat.and_le_right
          have ht3 : (Bits.bitField bh.fst 1 2) = 3 := by omega
          have htype : Block.BlockType.ofNat (Bits.bitField bh.fst 1 2) =
              .reserved := by rw [ht3]; decide
          simp only [htype] at h
          exact throw_ne_impossible (by decide) h

/-- A successful parse keeps the input bytes, advances by at least
the 3-byte header, stays within the input, and stores a content
byte for an RLE block. -/
theorem Block.parseBlock_ok (blockMax : Nat) (cursor : Bits.Cursor)
    {parsed : Block.Parsed} {cursor' : Bits.Cursor}
    (h : Block.parseBlock blockMax cursor = .ok (parsed, cursor')) :
    cursor'.bytes = cursor.bytes ∧ cursor.pos + 3 ≤ cursor'.pos ∧
      cursor'.pos ≤ cursor.bytes.size ∧
      (parsed.blockType = .rle → ∃ b, parsed.content = ⟨#[b]⟩) := by
  simp only [Block.parseBlock] at h
  rcases bind_ok_cases h with ⟨bh, hhead, h⟩
  obtain ⟨blockHeader, cursor1⟩ := bh
  have hpos1 : cursor1.pos = cursor.pos + 3 :=
    congrArg Bits.Cursor.pos (Bits.Cursor.readUIntLE_ok hhead)
  have hby1 : cursor1.bytes = cursor.bytes := by
    rw [Bits.Cursor.readUIntLE_ok hhead]
  have hsize1 : cursor1.bytes.size = cursor.bytes.size :=
    congrArg ByteArray.size hby1
  have hle1 : 3 ≤ cursor.bytes.size - cursor.pos :=
    Bits.Cursor.readUIntLE_ok_le hhead
  by_cases ht : (Bits.bitField blockHeader 1 2) = 0
  · have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) =
        .raw := by rw [ht]; decide
    simp only [htype] at h
    split at h
    · cases h
    · rcases bind_ok_cases h with ⟨p, hrb, hp⟩
      obtain ⟨content, cursor2⟩ := p
      cases hp
      dsimp only
      have hpos2 : cursor2.pos = cursor1.pos +
          (Bits.bitField blockHeader 3 21) :=
        congrArg Bits.Cursor.pos (Bits.Cursor.readBytes_ok hrb)
      have hby2 : cursor2.bytes = cursor1.bytes := by
        rw [Bits.Cursor.readBytes_ok hrb]
      have hle2 : (Bits.bitField blockHeader 3 21) ≤
          cursor1.bytes.size - cursor1.pos :=
        Bits.Cursor.readBytes_ok_le hrb
      refine ⟨hby2.trans hby1, by omega, by omega, ?_⟩
      intro hh
      cases hh
  · by_cases ht : (Bits.bitField blockHeader 1 2) = 1
    · have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) =
          .rle := by rw [ht]; decide
      simp only [htype] at h
      split at h
      · cases h
      · rcases bind_ok_cases h with ⟨p, hrb, hp⟩
        obtain ⟨byte, cursor2⟩ := p
        cases hp
        dsimp only
        have hpos2 : cursor2.pos = cursor1.pos + 1 :=
          congrArg Bits.Cursor.pos (Bits.Cursor.readByte_ok hrb)
        have hby2 : cursor2.bytes = cursor1.bytes := by
          rw [Bits.Cursor.readByte_ok hrb]
        have hle2 : 1 ≤ cursor1.bytes.size - cursor1.pos :=
          Bits.Cursor.readByte_ok_le hrb
        refine ⟨hby2.trans hby1, by omega, by omega, ?_⟩
        intro _
        exact ⟨byte, rfl⟩
    · by_cases ht : (Bits.bitField blockHeader 1 2) = 2
      · have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) =
            .compressed := by rw [ht]; decide
        simp only [htype] at h
        split at h
        · cases h
        · rcases bind_ok_cases h with ⟨p, hrb, hp⟩
          obtain ⟨content, cursor2⟩ := p
          cases hp
          dsimp only
          have hpos2 : cursor2.pos = cursor1.pos +
              (Bits.bitField blockHeader 3 21) :=
            congrArg Bits.Cursor.pos (Bits.Cursor.readBytes_ok hrb)
          have hby2 : cursor2.bytes = cursor1.bytes := by
            rw [Bits.Cursor.readBytes_ok hrb]
          have hle2 : (Bits.bitField blockHeader 3 21) ≤
              cursor1.bytes.size - cursor1.pos :=
            Bits.Cursor.readBytes_ok_le hrb
          refine ⟨hby2.trans hby1, by omega, by omega, ?_⟩
          intro hh
          cases hh
      · have hle : (Bits.bitField blockHeader 1 2) ≤ 3 :=
          Nat.and_le_right
        have ht3 : (Bits.bitField blockHeader 1 2) = 3 := by omega
        have htype : Block.BlockType.ofNat (Bits.bitField blockHeader 1 2) =
            .reserved := by rw [ht3]; decide
        simp only [htype] at h
        simp [throw_eq_error, Bind.bind, Except.bind] at h

/-- Executing a parsed block never returns `impossible`, given
that an RLE block carries its byte (as `parseBlock` guarantees)
and the context's tables are well-formed. -/
theorem Block.executeBlock_ne (blockMax : Nat) (ctx : Block.Ctx)
    (hctx : ∀ t, ctx.huffmanTable = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0)
    (hseq : ∀ tables, ctx.seqTables = some tables →
      tables.WellFormed)
    (output : ByteArray) (parsed : Block.Parsed)
    (hrle : parsed.blockType = .rle → ∃ b, parsed.content = ⟨#[b]⟩) :
    Block.executeBlock blockMax ctx output parsed ≠
      .error .impossible := by
  intro h
  cases hbt : parsed.blockType with
  | raw =>
    simp only [Block.executeBlock, hbt] at h
    exact pure_ne_impossible _ h
  | rle =>
    obtain ⟨b, hb⟩ := hrle hbt
    have hsome : parsed.content[0]? = some b := by simp only [hb]; rfl
    simp only [Block.executeBlock, hbt, hsome] at h
    exact pure_ne_impossible _ h
  | compressed =>
    simp only [Block.executeBlock, hbt] at h
    rcases bind_error_impossible_cases h with hsub | ⟨bo, hsub, h⟩
    · exact Block.decodeCompressedBlock_ne ctx hctx hseq _ _ hsub
    · split at h
      · simp [throw_eq_error, Bind.bind, Except.bind] at h
      · cases h
  | reserved =>
    simp only [Block.executeBlock, hbt] at h
    exact throw_ne_impossible (by decide) h

theorem Block.decodeBlock_ne (blockMax : Nat) (ctx : Block.Ctx)
    (hctx : ∀ t, ctx.huffmanTable = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0)
    (hseq : ∀ tables, ctx.seqTables = some tables →
      tables.WellFormed)
    (output : ByteArray) (cursor : Bits.Cursor) :
    Block.decodeBlock blockMax ctx output cursor ≠
      .error .impossible := by
  intro h
  simp only [Block.decodeBlock] at h
  rcases bind_error_impossible_cases h with hsub | ⟨pc, hparse, h⟩
  · exact Block.parseBlock_ne blockMax cursor hsub
  · obtain ⟨parsed, cursor1⟩ := pc
    rcases bind_error_impossible_cases h with hsub | ⟨bo, hexec, h⟩
    · exact Block.executeBlock_ne blockMax ctx hctx hseq output parsed
        (Block.parseBlock_ok blockMax cursor hparse).2.2.2 hsub
    · cases h

/-- Facts about a successful block: the carried Huffman table
stays well-formed, the cursor keeps the same bytes, advances by at
least the 3-byte header, and stays within the input. -/
theorem Block.decodeBlock_ok (blockMax : Nat) (ctx : Block.Ctx)
    (hctx : ∀ t, ctx.huffmanTable = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0)
    (hseq : ∀ tables, ctx.seqTables = some tables →
      tables.WellFormed)
    (output : ByteArray) (cursor : Bits.Cursor)
    {isLast : Bool} {blockOutput : Array UInt8}
    {cursor' : Bits.Cursor} {ctx' : Block.Ctx}
    (h : Block.decodeBlock blockMax ctx output cursor =
      .ok (isLast, blockOutput, cursor', ctx')) :
    (∀ t, ctx'.huffmanTable = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0) ∧
      (∀ tables, ctx'.seqTables = some tables →
        tables.WellFormed) ∧
      cursor'.bytes = cursor.bytes ∧
      cursor.pos + 3 ≤ cursor'.pos ∧
      cursor'.pos ≤ cursor.bytes.size := by
  simp only [Block.decodeBlock] at h
  rcases bind_ok_cases h with ⟨pc, hparse, h⟩
  obtain ⟨parsed, cursor1⟩ := pc
  obtain ⟨hbytes, hpos3, hposle, hrle⟩ :=
    Block.parseBlock_ok blockMax cursor hparse
  rcases bind_ok_cases h with ⟨bo, hexec, h⟩
  obtain ⟨blockOutput', ctx''⟩ := bo
  dsimp only at hexec
  cases h
  have hctx'' : (∀ t, ctx''.huffmanTable = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0) ∧
      (∀ tables, ctx''.seqTables = some tables →
        tables.WellFormed) := by
    cases hbt : parsed.blockType with
    | raw =>
      simp only [Block.executeBlock, hbt] at hexec
      cases hexec
      exact ⟨hctx, hseq⟩
    | rle =>
      obtain ⟨b, hb⟩ := hrle hbt
      have hsome : parsed.content[0]? = some b := by simp only [hb]; rfl
      simp only [Block.executeBlock, hbt, hsome] at hexec
      cases hexec
      exact ⟨hctx, hseq⟩
    | compressed =>
      simp only [Block.executeBlock, hbt] at hexec
      rcases bind_ok_cases hexec with ⟨bo2, hcomp, hexec⟩
      obtain ⟨blockOut, ctx1⟩ := bo2
      split at hexec
      · cases hexec
      · cases hexec
        exact Block.decodeCompressedBlock_ok ctx hctx hseq _ _ hcomp
    | reserved =>
      simp only [Block.executeBlock, hbt] at hexec
      simp [throw_eq_error, Bind.bind, Except.bind] at hexec
  exact ⟨hctx''.1, hctx''.2, hbytes, hpos3, hposle⟩


/-! ### Frame -/

theorem Frame.parseHeaderFields_ne (cursor : Bits.Cursor) :
    Frame.parseHeaderFields cursor ≠ .error .impossible := by
  intro h
  simp only [Frame.parseHeaderFields] at h
  rcases bind_error_impossible_cases h with hsub | ⟨pb, hsub, h⟩
  · exact Bits.Cursor.readByte_ne _ hsub
  · split at h
    · simp [throw_eq_error, Bind.bind, Except.bind] at h
    · split at h
      · rcases bind_error_impossible_cases h with hsub | ⟨pw, hsub, h⟩
        · cases hsub
        · rcases bind_error_impossible_cases h with hsub | ⟨pd, hsub, h⟩
          · exact Bits.Cursor.readUIntLE_ne _ _ hsub
          · rcases bind_error_impossible_cases h with hsub | ⟨ps, hsub, h⟩
            · exact Bits.Cursor.readUIntLE_ne _ _ hsub
            · split at h <;> first | cases h |
                (by_cases hb : ps.fst ≥ 2 ^ 64 - 2 <;>
                  simp [hb, throw_eq_error, Except.pure_ok, Bind.bind,
                    Except.bind] at h)
      · rcases bind_error_impossible_cases h with hsub | ⟨pw, hsub, h⟩
        · exact Bits.Cursor.readByte_ne _ hsub
        · rcases bind_error_impossible_cases h with hsub | ⟨pw2, hsub, h⟩
          · cases hsub
          · rcases bind_error_impossible_cases h with hsub | ⟨pd, hsub, h⟩
            · exact Bits.Cursor.readUIntLE_ne _ _ hsub
            · rcases bind_error_impossible_cases h with hsub | ⟨ps, hsub, h⟩
              · exact Bits.Cursor.readUIntLE_ne _ _ hsub
              · split at h <;> first | cases h |
                (by_cases hb : ps.fst ≥ 2 ^ 64 - 2 <;>
                  simp [hb, throw_eq_error, Except.pure_ok, Bind.bind,
                    Except.bind] at h)

theorem Frame.parseHeader_ne (maxWindowSize : Nat)
    (cursor : Bits.Cursor) :
    Frame.parseHeader maxWindowSize cursor ≠ .error .impossible := by
  intro h
  simp only [Frame.parseHeader] at h
  rcases bind_error_impossible_cases h with hsub | ⟨p, hsub, h⟩
  · exact Frame.parseHeaderFields_ne _ hsub
  · split at h
    · simp [throw_eq_error, Bind.bind, Except.bind] at h
    · cases h

set_option maxHeartbeats 1600000 in
/-- A successful header parse keeps the same bytes, advances by at
least the descriptor byte, and stays within the input. -/
theorem Frame.parseHeaderFields_ok (cursor : Bits.Cursor)
    {header : Frame.Header} {cursor' : Bits.Cursor}
    (h : Frame.parseHeaderFields cursor = .ok (header, cursor')) :
    cursor'.bytes = cursor.bytes ∧
      cursor.pos + 1 ≤ cursor'.pos ∧
      cursor'.pos ≤ cursor.bytes.size := by
  simp only [Frame.parseHeaderFields] at h
  rcases bind_ok_cases h with ⟨pb, hdesc, h⟩
  obtain ⟨descByte, cursor1⟩ := pb
  dsimp only at h
  have hpos1 : cursor1.pos = cursor.pos + 1 :=
    congrArg Bits.Cursor.pos (Bits.Cursor.readByte_ok hdesc)
  have hby1 : cursor1.bytes = cursor.bytes := by
    rw [Bits.Cursor.readByte_ok hdesc]
  have hsize1 : cursor1.bytes.size = cursor.bytes.size :=
    congrArg ByteArray.size hby1
  have hle1 : 1 ≤ cursor.bytes.size - cursor.pos :=
    Bits.Cursor.readByte_ok_le hdesc
  by_cases hres : (Bits.bitField descByte.toNat 3 1 != 0) = true
  · rw [ite_eq_left hres] at h
    simp only [throw_eq_error, Bind.bind, Except.bind_error] at h
    cases h
  · rw [ite_eq_right hres] at h
    by_cases hseg : ((Bits.bitField descByte.toNat 5 1) == 1) = true
    · rw [ite_eq_left hseg] at h
      rcases bind_ok_cases h with ⟨pw, hpw, h⟩
      have hpw2 : pw.snd = cursor1 :=
        (congrArg Prod.snd (Except.ok.inj hpw)).symm
      rcases bind_ok_cases h with ⟨pd, hdict, h⟩
      obtain ⟨dictId, cursor2⟩ := pd
      have hpos2 := by
        have h2 := congrArg Bits.Cursor.pos
          (Bits.Cursor.readUIntLE_ok hdict)
        rwa [hpw2] at h2
      have hby2 : cursor2.bytes = cursor1.bytes := by
        have h2 : cursor2 = { pw.snd with pos := pw.snd.pos +
          (match (Bits.bitField descByte.toNat 0 2) with
          | 0 => 0 | 1 => 1 | 2 => 2 | _ => 4) } :=
          Bits.Cursor.readUIntLE_ok hdict
        rw [h2, hpw2]
      have hsize2 : cursor2.bytes.size = cursor.bytes.size :=
        congrArg ByteArray.size (hby2.trans hby1)
      have hle2 := by
        have h2 := Bits.Cursor.readUIntLE_ok_le hdict
        rwa [hpw2] at h2
      rcases bind_ok_cases h with ⟨ps, hcont, hp⟩
      obtain ⟨storedSize, cursor3⟩ := ps
      dsimp only at hcont
      have hpos3 :=
        congrArg Bits.Cursor.pos (Bits.Cursor.readUIntLE_ok hcont)
      have hby3 : cursor3.bytes = cursor2.bytes := by
        rw [Bits.Cursor.readUIntLE_ok hcont]
      have hsize3 : cursor3.bytes.size = cursor.bytes.size :=
        congrArg ByteArray.size
          (hby3.trans (hby2.trans hby1))
      have hle3 := Bits.Cursor.readUIntLE_ok_le hcont
      have hv4 : Bits.bitField descByte.toNat 6 2 < 4 := by
        have h5 : Bits.bitField descByte.toNat 6 2 ≤
            2 ^ 2 - 1 := Nat.and_le_right
        omega

      have hcur : cursor' = cursor3 := by
        by_cases h0 : Bits.bitField descByte.toNat 6 2 = 0
        · rw [h0] at hp
          simp only [] at hp
          first
            | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
               exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
            | exact (congrArg Prod.snd (Except.ok.inj hp)).symm
            | (split at hp
               · obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                 exact (congrArg Prod.snd (Except.ok.inj hp)).symm
               · first
                   | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                      exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                   | exact (congrArg Prod.snd (Except.ok.inj hp)).symm
                   | (split at hp
                      · simp only [throw_eq_error, Bind.bind,
                          Except.bind_error] at hp
                        cases hp
                      · first
                          | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                             exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                          | exact (congrArg Prod.snd (Except.ok.inj hp)).symm))
        · by_cases h1 : Bits.bitField descByte.toNat 6 2 = 1
          · rw [h1] at hp
            simp only [] at hp
            first
              | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                 exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
              | exact (congrArg Prod.snd (Except.ok.inj hp)).symm
              | (split at hp
                 · simp only [throw_eq_error, Bind.bind,
                     Except.bind_error] at hp
                   cases hp
                 · first
                     | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                        exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                     | exact (congrArg Prod.snd (Except.ok.inj hp)).symm
                     | (split at hp
                        · simp only [throw_eq_error, Bind.bind,
                            Except.bind_error] at hp
                          cases hp
                        · first
                            | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                               exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                            | exact (congrArg Prod.snd (Except.ok.inj hp)).symm))
          · by_cases h2 : Bits.bitField descByte.toNat 6 2 = 2
            · rw [h2] at hp
              simp only [] at hp
              first
                | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                   exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                | exact (congrArg Prod.snd (Except.ok.inj hp)).symm
                | (split at hp
                   · simp only [throw_eq_error, Bind.bind,
                       Except.bind_error] at hp
                     cases hp
                   · first
                       | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                          exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                       | exact (congrArg Prod.snd (Except.ok.inj hp)).symm
                       | (split at hp
                          · simp only [throw_eq_error, Bind.bind,
                              Except.bind_error] at hp
                            cases hp
                          · first
                              | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                                 exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                              | exact (congrArg Prod.snd (Except.ok.inj hp)).symm))
            · have h3 : Bits.bitField descByte.toNat 6 2 = 3 := by
                omega
              rw [h3] at hp
              simp only [] at hp
              simp only [show ((8 : Nat) == 0) = false from rfl,
                show ((8 : Nat) == 2) = false from rfl,
                show ((8 : Nat) == 8) = true from rfl,
                Bool.false_eq_true, if_false, if_true] at hp
              simp only [Bool.true_and] at hp
              by_cases hbig : storedSize ≥ 2 ^ 64 - 2
              · have hbig' : (decide (storedSize ≥
                    2 ^ 64 - 2)) = true := by simp [hbig]
                rw [if_pos hbig'] at hp
                simp only [throw_eq_error, Bind.bind,
                  Except.bind_error] at hp
                cases hp
              · have hbig' : ¬ ((decide (storedSize ≥
                    2 ^ 64 - 2)) = true) := by simp [hbig]
                rw [if_neg hbig'] at hp
                first
                  | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                     exact (congrArg Prod.snd (Except.ok.inj
                       hp)).symm)
                  | exact (congrArg Prod.snd (Except.ok.inj
                      hp)).symm

      dsimp only at hpos2 hpos3
      have hpos' : cursor'.pos = cursor3.pos :=
        congrArg Bits.Cursor.pos hcur
      refine ⟨by rw [hcur]; exact hby3.trans (hby2.trans hby1), ?_, ?_⟩
      · rw [hpos']
        omega
      · rw [hpos']
        have hup1 : cursor1.pos ≤ cursor.bytes.size := by omega
        have hup2 : cursor2.pos ≤ cursor2.bytes.size := by omega
        have hup3 : cursor3.pos ≤ cursor2.bytes.size := by omega
        omega
    · rw [ite_eq_right hseg] at h
      cases hwin : cursor1.readByte with
      | error e =>
        simp only [hwin, Bind.bind, Except.bind_error] at h
        cases h
      | ok pw =>
        simp only [hwin, Bind.bind, Except.bind_ok] at h
        obtain ⟨windowByte, cursor1a⟩ := pw
        have hpos1a : cursor1a.pos = cursor1.pos + 1 :=
          congrArg Bits.Cursor.pos (Bits.Cursor.readByte_ok hwin)
        have hby1a : cursor1a.bytes = cursor1.bytes := by
          rw [Bits.Cursor.readByte_ok hwin]
        have hsize1a : cursor1a.bytes.size = cursor.bytes.size :=
          congrArg ByteArray.size (hby1a.trans hby1)
        have hle1a : 1 ≤ cursor1.bytes.size - cursor1.pos :=
          Bits.Cursor.readByte_ok_le hwin
        obtain ⟨pw2, hpw2, h⟩ := bind_ok_cases h
        have hcw : pw2.snd = cursor1a :=
          (congrArg Prod.snd (Except.ok.inj hpw2)).symm
        obtain ⟨pd, hdict, h⟩ := bind_ok_cases h
        obtain ⟨dictId, cursor2⟩ := pd
        have hpos2 :=
          congrArg Bits.Cursor.pos (Bits.Cursor.readUIntLE_ok hdict)
        rw [hcw] at hpos2
        have hby2 : cursor2.bytes = cursor1a.bytes := by
          rw [Bits.Cursor.readUIntLE_ok hdict, hcw]
        have hsize2 : cursor2.bytes.size = cursor.bytes.size :=
          congrArg ByteArray.size (hby2.trans (hby1a.trans hby1))
        have hle2 := Bits.Cursor.readUIntLE_ok_le hdict
        rw [hcw] at hle2
        rcases bind_ok_cases h with ⟨ps, hcont, hp⟩
        obtain ⟨storedSize, cursor3⟩ := ps
        dsimp only at hcont
        have hpos3 :=
          congrArg Bits.Cursor.pos (Bits.Cursor.readUIntLE_ok hcont)
        have hby3 : cursor3.bytes = cursor2.bytes := by
          rw [Bits.Cursor.readUIntLE_ok hcont]
        have hsize3 : cursor3.bytes.size = cursor.bytes.size :=
          congrArg ByteArray.size
            (hby3.trans (hby2.trans (hby1a.trans hby1)))
        have hle3 := Bits.Cursor.readUIntLE_ok_le hcont
        have hv4 : Bits.bitField descByte.toNat 6 2 < 4 := by
          have h5 : Bits.bitField descByte.toNat 6 2 ≤
              2 ^ 2 - 1 := Nat.and_le_right
          omega
        have hcur : cursor' = cursor3 := by
          by_cases h0 : Bits.bitField descByte.toNat 6 2 = 0
          · rw [h0] at hp
            simp only [] at hp
            first
              | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                 exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
              | exact (congrArg Prod.snd (Except.ok.inj hp)).symm
              | (split at hp
                 · obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                   exact (congrArg Prod.snd (Except.ok.inj hp)).symm
                 · first
                     | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                        exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                     | exact (congrArg Prod.snd (Except.ok.inj hp)).symm
                     | (split at hp
                        · simp only [throw_eq_error, Bind.bind,
                            Except.bind_error] at hp
                          cases hp
                        · first
                            | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                               exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                            | exact (congrArg Prod.snd (Except.ok.inj hp)).symm))
          · by_cases h1 : Bits.bitField descByte.toNat 6 2 = 1
            · rw [h1] at hp
              simp only [] at hp
              first
                | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                   exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                | exact (congrArg Prod.snd (Except.ok.inj hp)).symm
                | (split at hp
                   · simp only [throw_eq_error, Bind.bind,
                       Except.bind_error] at hp
                     cases hp
                   · first
                       | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                          exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                       | exact (congrArg Prod.snd (Except.ok.inj hp)).symm
                       | (split at hp
                          · simp only [throw_eq_error, Bind.bind,
                              Except.bind_error] at hp
                            cases hp
                          · first
                              | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                                 exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                              | exact (congrArg Prod.snd (Except.ok.inj hp)).symm))
            · by_cases h2 : Bits.bitField descByte.toNat 6 2 = 2
              · rw [h2] at hp
                simp only [] at hp
                first
                  | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                     exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                  | exact (congrArg Prod.snd (Except.ok.inj hp)).symm
                  | (split at hp
                     · simp only [throw_eq_error, Bind.bind,
                         Except.bind_error] at hp
                       cases hp
                     · first
                         | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                            exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                         | exact (congrArg Prod.snd (Except.ok.inj hp)).symm
                         | (split at hp
                            · simp only [throw_eq_error, Bind.bind,
                                Except.bind_error] at hp
                              cases hp
                            · first
                                | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                                   exact (congrArg Prod.snd (Except.ok.inj hp)).symm)
                                | exact (congrArg Prod.snd (Except.ok.inj hp)).symm))
              · have h3 : Bits.bitField descByte.toNat 6 2 = 3 := by
                  omega
                rw [h3] at hp
                simp only [] at hp
                simp only [show ((8 : Nat) == 0) = false from rfl,
                  show ((8 : Nat) == 2) = false from rfl,
                  show ((8 : Nat) == 8) = true from rfl,
                  Bool.false_eq_true, if_false, if_true] at hp
                simp only [Bool.true_and] at hp
                by_cases hbig : storedSize ≥ 2 ^ 64 - 2
                · have hbig' : (decide (storedSize ≥
                      2 ^ 64 - 2)) = true := by simp [hbig]
                  rw [if_pos hbig'] at hp
                  simp only [throw_eq_error, Bind.bind,
                    Except.bind_error] at hp
                  cases hp
                · have hbig' : ¬ ((decide (storedSize ≥
                      2 ^ 64 - 2)) = true) := by simp [hbig]
                  rw [if_neg hbig'] at hp
                  first
                    | (obtain ⟨q, _hq, hp⟩ := bind_ok_cases hp
                       exact (congrArg Prod.snd (Except.ok.inj
                         hp)).symm)
                    | exact (congrArg Prod.snd (Except.ok.inj
                        hp)).symm

        dsimp only at hpos2 hpos3 hle2
        have hpos' : cursor'.pos = cursor3.pos :=
          congrArg Bits.Cursor.pos hcur
        refine ⟨by rw [hcur]; exact hby3.trans (hby2.trans (hby1a.trans hby1)), ?_, ?_⟩
        · rw [hpos']
          omega
        · rw [hpos']
          have hup1a : cursor1a.pos ≤ cursor1a.bytes.size := by omega
          have hup2 : cursor2.pos ≤ cursor2.bytes.size := by omega
          have hup3 : cursor3.pos ≤ cursor2.bytes.size := by omega
          omega
/-- A successful `parseHeader` keeps the same bytes, advances, and
stays within the input. -/
theorem Frame.parseHeader_ok (maxWindowSize : Nat)
    (cursor : Bits.Cursor)
    {header : Frame.Header} {cursor' : Bits.Cursor}
    (h : Frame.parseHeader maxWindowSize cursor =
      .ok (header, cursor')) :
    cursor'.bytes = cursor.bytes ∧
      cursor.pos + 1 ≤ cursor'.pos ∧
      cursor'.pos ≤ cursor.bytes.size := by
  simp only [Frame.parseHeader] at h
  rcases bind_ok_cases h with ⟨p, hf, h⟩
  obtain ⟨header1, cursor1⟩ := p
  by_cases hbig : header1.windowSize > maxWindowSize
  · rw [if_pos hbig] at h
    simp only [throw_eq_error] at h
    cases h
  · rw [if_neg hbig] at h
    cases h
    exact Frame.parseHeaderFields_ok cursor hf


/-- The block loop never returns `.impossible`, and a successful
loop keeps the carried context's Huffman table well-formed,
advances the cursor by at least one block header, and stays
within the input. The state invariant counts input bytes against
blocks decoded: every block consumes at least its 3-byte header,
so `size + 1` iterations can only end through a `.done`. -/
theorem Frame.decodeBlocks_final (blockMax : Nat) (ctx : Block.Ctx)
    (hctx : ∀ t, ctx.huffmanTable = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0)
    (hseq : ∀ tables, ctx.seqTables = some tables →
      tables.WellFormed)
    (output : Array UInt8) (cursor : Bits.Cursor) :
    Frame.decodeBlocks blockMax ctx output cursor ≠
        .error .impossible ∧
      ∀ (produced : Array UInt8) (cursor' : Bits.Cursor)
        (ctx' : Block.Ctx),
        Frame.decodeBlocks blockMax ctx output cursor =
            .ok (produced, cursor', ctx') →
          (∀ t, ctx'.huffmanTable = some t →
            t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
            ∀ i < t.entries.size,
              ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0) ∧
            (∀ tables, ctx'.seqTables = some tables →
              tables.WellFormed) ∧
            cursor'.bytes = cursor.bytes ∧
            cursor.pos + 3 ≤ cursor'.pos ∧
            cursor'.pos ≤ cursor.bytes.size := by
  rw [Monotonicity.decodeBlocks_forIn]
  simp only [Std.Legacy.Range.forIn_eq_forIn_range']
  dsimp only [Std.Legacy.Range.size]
  rw [show (cursor.bytes.size + 1 - 0 + 1 - 1) / 1 =
    cursor.bytes.size + 1 by omega]
  obtain ⟨hne, hfin⟩ := forIn_preserves_ne
    (init := (none, ctx, output, cursor))
    (xs := List.range' 0 (cursor.bytes.size + 1) 1)
    (P := fun as st =>
      (∀ t, st.2.1.huffmanTable = some t →
        t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
        ∀ i < t.entries.size,
          ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0) ∧
      (∀ tables, st.2.1.seqTables = some tables →
        tables.WellFormed) ∧
      st.2.2.2.bytes = cursor.bytes ∧
      cursor.pos ≤ st.2.2.2.pos ∧
      (st.1 = none → 3 * (cursor.bytes.size + 1 - as.length) ≤
        st.2.2.2.pos) ∧
      (st.1 = none → st.2.2.2.pos ≤ cursor.bytes.size ∨
        (st.2.2.2.pos = cursor.pos ∧
          as.length = cursor.bytes.size + 1)) ∧
      (st.1 = none ∨ as.length = 0) ∧
      (∀ out c' x', st.1 = some (out, c', x') →
        x' = st.2.1 ∧ c' = st.2.2.2 ∧ out = st.2.2.1 ∧
        cursor.pos + 3 ≤ c'.pos ∧ c'.pos ≤ cursor.bytes.size))
    (step := fun _ st => Monotonicity.blockStep blockMax st)
    (by
      intro a as st hP
      obtain ⟨hfact, hseqSt, hbytes, hmono, hcount, hbound, hne0,
        hslot⟩ := hP
      simp only [List.length_cons] at hcount hbound hne0
      have hstnone : st.1 = none := by
        cases hne0 with
        | inl hh => exact hh
        | inr hh => omega
      have hcount0 := hcount hstnone
      have hsize0 : st.2.2.2.bytes.size = cursor.bytes.size :=
        congrArg ByteArray.size hbytes
      refine ⟨?_, ?_, ?_⟩
      · intro h
        simp only [Monotonicity.blockStep] at h
        rcases bind_error_impossible_cases h with
          hsub | ⟨p, hdec, h⟩
        · exact Block.decodeBlock_ne blockMax st.2.1 hfact hseqSt
            ⟨st.2.2.1⟩ st.2.2.2 hsub
        · obtain ⟨isLast, blockOutput, cursor', ctx'⟩ := p
          by_cases hlast : isLast = true
          · rw [ite_eq_left hlast] at h
            simp [Except.pure_ok] at h
          · rw [ite_eq_right hlast] at h
            simp [Except.pure_ok] at h
      · intro b' hb
        simp only [Monotonicity.blockStep] at hb
        rcases bind_ok_cases hb with ⟨p, hdec, h⟩
        obtain ⟨isLast, blockOutput, cursor', ctx'⟩ := p
        have hdecOk := Block.decodeBlock_ok blockMax st.2.1 hfact
          hseqSt ⟨st.2.2.1⟩ st.2.2.2 hdec
        obtain ⟨hfact', hseq', hbytes', hpos3, hposle⟩ := hdecOk
        by_cases hlast : isLast = true
        · rw [ite_eq_left hlast] at h
          simp only [Except.pure_ok] at h
          cases h
        · rw [ite_eq_right hlast] at h
          simp only [Except.pure_ok, Except.ok.injEq] at h
          cases h
          dsimp only
          exact ⟨hfact', hseq', hbytes'.trans hbytes, by omega,
            fun _ => by omega, fun _ => Or.inl (by omega),
            Or.inl rfl, fun out c' x' hh => by cases hh⟩
      · intro b' hb
        simp only [Monotonicity.blockStep] at hb
        rcases bind_ok_cases hb with ⟨p, hdec, h⟩
        obtain ⟨isLast, blockOutput, cursor', ctx'⟩ := p
        have hdecOk := Block.decodeBlock_ok blockMax st.2.1 hfact
          hseqSt ⟨st.2.2.1⟩ st.2.2.2 hdec
        obtain ⟨hfact', hseq', hbytes', hpos3, hposle⟩ := hdecOk
        by_cases hlast : isLast = true
        · rw [ite_eq_left hlast] at h
          simp only [Except.pure_ok, Except.ok.injEq] at h
          cases h
          dsimp only
          refine ⟨hfact', hseq', hbytes'.trans hbytes, by omega,
            fun hh => by simp at hh, fun hh => by simp at hh,
            Or.inr rfl, ?_⟩
          intro out c' x' hh
          have hprod := Option.some.inj hh
          have e1 : out = st.2.2.1 ++ blockOutput :=
            (congrArg Prod.fst hprod).symm
          have e2 : c' = cursor' :=
            (congrArg (fun r => r.2.1) hprod).symm
          have e3 : x' = ctx' :=
            (congrArg (fun r => r.2.2) hprod).symm
          exact ⟨e3, e2, e1, by rw [e2]; omega, by rw [e2]; omega⟩
        · rw [ite_eq_right hlast] at h
          simp only [Except.pure_ok] at h
          cases h)
    (by
      refine ⟨hctx, hseq, rfl, Nat.le_refl _, fun _ => ?_,
        fun _ => ?_, Or.inl rfl,
        fun out c' x' hh => by dsimp only at hh; cases hh⟩
      · simp [List.length_range']
      · exact Or.inr ⟨rfl, List.length_range'⟩)
  refine ⟨?_, ?_⟩
  · intro h
    rcases bind_error_impossible_cases h with hsub | ⟨st, hsub, h⟩
    · exact hne hsub
    · have hP := hfin st hsub
      obtain ⟨slot, ctxs, prods, curs⟩ := st
      cases slot with
      | some r =>
        cases h
      | none =>
        simp only [throw_eq_error] at h
        obtain ⟨-, -, -, -, hcount, hbound, -, -⟩ := hP
        have hcount0 := hcount rfl
        have hbound0 := hbound rfl
        dsimp only at hcount0 hbound0
        simp only [List.length_nil] at hcount0 hbound0
        omega
  · intro produced cursor' ctx' h
    rcases bind_ok_cases h with ⟨st, hfor, h⟩
    have hP := hfin st hfor
    obtain ⟨slot, ctxs, prods, curs⟩ := st
    cases slot with
    | none =>
      simp only [throw_eq_error] at h
      cases h
    | some r =>
      obtain ⟨out, c', x'⟩ := r
      simp only [Except.pure_ok, Except.ok.injEq,
        Prod.mk.injEq] at h
      obtain ⟨h1, h2, h3⟩ := h
      subst h1
      subst h2
      subst h3
      obtain ⟨hfact, hseqF, hbytes, -, -, -, -, hslotf⟩ := hP
      obtain ⟨hx, hc, -, hge, hle⟩ := hslotf out c' x' rfl
      exact ⟨by rw [hx]; exact hfact, by rw [hx]; exact hseqF,
        by rw [hc]; exact hbytes, hge, hle⟩

theorem Frame.decodeBlocks_ne (blockMax : Nat) (ctx : Block.Ctx)
    (hctx : ∀ t, ctx.huffmanTable = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0)
    (hseq : ∀ tables, ctx.seqTables = some tables →
      tables.WellFormed)
    (output : Array UInt8) (cursor : Bits.Cursor) :
    Frame.decodeBlocks blockMax ctx output cursor ≠
      .error .impossible :=
  (Frame.decodeBlocks_final blockMax ctx hctx hseq output
    cursor).1

/-- Facts about a successful block loop: the carried context's
Huffman table stays well-formed, the cursor keeps the same bytes,
advances by at least one block header, and stays within the
input. -/
theorem Frame.decodeBlocks_ok (blockMax : Nat) (ctx : Block.Ctx)
    (hctx : ∀ t, ctx.huffmanTable = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0)
    (hseq : ∀ tables, ctx.seqTables = some tables →
      tables.WellFormed)
    (output : Array UInt8) (cursor : Bits.Cursor)
    {produced : Array UInt8} {cursor' : Bits.Cursor}
    {ctx' : Block.Ctx}
    (h : Frame.decodeBlocks blockMax ctx output cursor =
      .ok (produced, cursor', ctx')) :
    (∀ t, ctx'.huffmanTable = some t →
      t.maxNumBits ≤ 57 ∧ t.entries.size = 2 ^ t.maxNumBits ∧
      ∀ i < t.entries.size,
        ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0) ∧
      (∀ tables, ctx'.seqTables = some tables →
        tables.WellFormed) ∧
      cursor'.bytes = cursor.bytes ∧
      cursor.pos + 3 ≤ cursor'.pos ∧
      cursor'.pos ≤ cursor.bytes.size :=
  (Frame.decodeBlocks_final blockMax ctx hctx hseq output
    cursor).2 produced cursor' ctx' h

theorem Frame.decodeFrameAfterMagic_ne (cfg : DecoderConfig)
    (dict : Dictionary.Dictionary)
    (cursor : Bits.Cursor) :
    Frame.decodeFrameAfterMagic cfg dict cursor ≠
      .error .impossible := by
  intro h
  simp only [Frame.decodeFrameAfterMagic] at h
  rcases bind_error_impossible_cases h with hsub | ⟨ph, hsub, h⟩
  · exact Frame.parseHeader_ne _ _ hsub
  · obtain ⟨header, cursor2⟩ := ph
    by_cases hdictid :
        ((header.dictId != 0 && dict.id != header.dictId) = true)
    · simp [hdictid, throw_eq_error, Bind.bind, Except.bind] at h
    · rw [ite_eq_right hdictid] at h
      have hctx0 : ∀ t, (Block.initialCtx cfg
            header.windowSize dict).huffmanTable = some t →
            t.maxNumBits ≤ 57 ∧
              t.entries.size = 2 ^ t.maxNumBits ∧
              ∀ i < t.entries.size,
                ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0 := by
        intro t ht
        have hw := (dict.wellFormed).1 t ht
        refine ⟨Nat.le_trans hw.1 (by decide), hw.2.1, ?_⟩
        intro i hi
        exact ⟨t.entries[i], Array.getElem?_eq_getElem hi,
          (hw.2.2 i hi).1⟩
      rcases bind_error_impossible_cases h with
        hsub | ⟨po, hsub, h⟩
      · exact Frame.decodeBlocks_ne _ _ hctx0 (dict.wellFormed).2 _ _ hsub
      · obtain ⟨out, cursor3, ctx3⟩ := po
        dsimp only at h
        cases hfc : header.frameContentSize with
        | none =>
          simp only [hfc] at h
          by_cases hcs : header.checksumFlag = true
          · rw [ite_eq_left hcs] at h
            rcases bind_error_impossible_cases h with
              hsub | ⟨ps, hsub, h⟩
            · exact Bits.Cursor.readUIntLE_ne _ _ hsub
            · obtain ⟨stored, cursor4⟩ := ps
              dsimp only at h
              by_cases hsum : ((stored != Bits.bitField
                  (Xxhash64.xxh64 ⟨out⟩).toNat 0 32) = true)
              · simp [hsum, throw_eq_error, Bind.bind,
                  Except.bind] at h
              · rw [ite_eq_right hsum] at h
                exact pure_ne_impossible _ h
          · rw [ite_eq_right hcs] at h
            exact pure_ne_impossible _ h
        | some expectedSize =>
          simp only [hfc] at h
          by_cases hlen : ((out.size != expectedSize) = true)
          · simp [hlen, throw_eq_error, Bind.bind, Except.bind] at h
          · rw [ite_eq_right hlen] at h
            by_cases hcs : header.checksumFlag = true
            · rw [ite_eq_left hcs] at h
              rcases bind_error_impossible_cases h with
                hsub | ⟨ps, hsub, h⟩
              · exact Bits.Cursor.readUIntLE_ne _ _ hsub
              · obtain ⟨stored, cursor4⟩ := ps
                dsimp only at h
                by_cases hsum : ((stored != Bits.bitField
                    (Xxhash64.xxh64 ⟨out⟩).toNat 0 32) = true)
                · simp [hsum, throw_eq_error, Bind.bind,
                    Except.bind] at h
                · rw [ite_eq_right hsum] at h
                  exact pure_ne_impossible _ h
            · rw [ite_eq_right hcs] at h
              exact pure_ne_impossible _ h

/-- A successful frame body (magic already consumed) keeps the
same input bytes, consumes at least the header byte and one block
header (4 bytes), and stays within the input. -/
theorem Frame.decodeFrameAfterMagic_ok (cfg : DecoderConfig)
    (dict : Dictionary.Dictionary)
    (cursor : Bits.Cursor)
    {output : Array UInt8} {cursor' : Bits.Cursor}
    (h : Frame.decodeFrameAfterMagic cfg dict cursor =
      .ok (output, cursor')) :
    cursor'.bytes = cursor.bytes ∧
      cursor.pos + 4 ≤ cursor'.pos ∧
      cursor'.pos ≤ cursor.bytes.size := by
  simp only [Frame.decodeFrameAfterMagic] at h
  rcases bind_ok_cases h with ⟨ph, hh, h⟩
  obtain ⟨header, cursor2⟩ := ph
  obtain ⟨hby2, hpos2, hle2⟩ :=
    Frame.parseHeader_ok cfg.maxWindowSize cursor hh
  have hsize2 : cursor2.bytes.size = cursor.bytes.size :=
    congrArg ByteArray.size hby2
  by_cases hdictid :
      ((header.dictId != 0 && dict.id != header.dictId) = true)
  · rw [ite_eq_left hdictid] at h
    simp only [throw_eq_error] at h
    cases h
  · rw [ite_eq_right hdictid] at h
    have hctx0 : ∀ t, (Block.initialCtx cfg
          header.windowSize dict).huffmanTable = some t →
          t.maxNumBits ≤ 57 ∧
            t.entries.size = 2 ^ t.maxNumBits ∧
            ∀ i < t.entries.size,
              ∃ e, t.entries[i]? = some e ∧ e.numBits ≠ 0 := by
      intro t ht
      have hw := (dict.wellFormed).1 t ht
      refine ⟨Nat.le_trans hw.1 (by decide), hw.2.1, ?_⟩
      intro i hi
      exact ⟨t.entries[i], Array.getElem?_eq_getElem hi,
        (hw.2.2 i hi).1⟩
    rcases bind_ok_cases h with ⟨po, hb, h⟩
    obtain ⟨out, cursor3, ctx3⟩ := po
    obtain ⟨-, -, hby3, hpos3, hle3⟩ := Frame.decodeBlocks_ok
      (min header.windowSize Block.maxBlockSize)
      (Block.initialCtx cfg header.windowSize dict)
      hctx0 (dict.wellFormed).2 #[] cursor2 hb
    have hsize3 : cursor3.bytes.size = cursor.bytes.size :=
      congrArg ByteArray.size (hby3.trans hby2)
    cases hfc : header.frameContentSize with
    | none =>
      simp only [hfc] at h
      by_cases hcs : header.checksumFlag = true
      · rw [ite_eq_left hcs] at h
        rcases bind_ok_cases h with ⟨ps, hcs2, h⟩
        obtain ⟨stored, cursor4⟩ := ps
        have hpos4 : cursor4.pos = cursor3.pos + 4 :=
          congrArg Bits.Cursor.pos (Bits.Cursor.readUIntLE_ok hcs2)
        have hby4 : cursor4.bytes = cursor3.bytes := by
          rw [Bits.Cursor.readUIntLE_ok hcs2]
        have hsize4 : cursor4.bytes.size = cursor.bytes.size := by
          rw [hby4]
          exact hsize3
        have hle4 : 4 ≤ cursor3.bytes.size - cursor3.pos :=
          Bits.Cursor.readUIntLE_ok_le hcs2
        by_cases hsum : ((stored != Bits.bitField
            (Xxhash64.xxh64 ⟨out⟩).toNat 0 32) = true)
        · rw [ite_eq_left hsum] at h
          simp only [throw_eq_error] at h
          cases h
        · rw [ite_eq_right hsum] at h
          obtain rfl : cursor' = cursor4 :=
            (congrArg Prod.snd (Except.ok.inj h)).symm
          exact ⟨hby4.trans (hby3.trans hby2), by omega, by omega⟩
      · rw [ite_eq_right hcs] at h
        cases h
        exact ⟨hby3.trans hby2, by omega, by omega⟩
    | some expectedSize =>
      simp only [hfc] at h
      by_cases hlen : ((out.size != expectedSize) = true)
      · rw [ite_eq_left hlen] at h
        simp only [throw_eq_error] at h
        cases h
      · rw [ite_eq_right hlen] at h
        by_cases hcs : header.checksumFlag = true
        · rw [ite_eq_left hcs] at h
          rcases bind_ok_cases h with ⟨ps, hcs2, h⟩
          obtain ⟨stored, cursor4⟩ := ps
          have hpos4 : cursor4.pos = cursor3.pos + 4 :=
            congrArg Bits.Cursor.pos (Bits.Cursor.readUIntLE_ok hcs2)
          have hby4 : cursor4.bytes = cursor3.bytes := by
            rw [Bits.Cursor.readUIntLE_ok hcs2]
          have hsize4 : cursor4.bytes.size = cursor.bytes.size := by
            rw [hby4]
            exact hsize3
          have hle4 : 4 ≤ cursor3.bytes.size - cursor3.pos :=
            Bits.Cursor.readUIntLE_ok_le hcs2
          by_cases hsum : ((stored != Bits.bitField
              (Xxhash64.xxh64 ⟨out⟩).toNat 0 32) = true)
          · rw [ite_eq_left hsum] at h
            simp only [throw_eq_error] at h
            cases h
          · rw [ite_eq_right hsum] at h
            obtain rfl : cursor' = cursor4 :=
              (congrArg Prod.snd (Except.ok.inj h)).symm
            exact ⟨hby4.trans (hby3.trans hby2), by omega,
              by omega⟩
        · rw [ite_eq_right hcs] at h
          cases h
          exact ⟨hby3.trans hby2, by omega, by omega⟩

/-- One dictionary FSE table read cannot return `.impossible`. -/
theorem Dictionary.readFse_ne (cursor : Bits.Cursor)
    (symbolType : Sequences.SymbolType) :
    Dictionary.readFse cursor symbolType ≠ .error .impossible := by
  intro h
  simp only [Dictionary.readFse] at h
  rcases bind_error_impossible_cases h with hsub | ⟨p, -, h⟩
  · exact Fse.decodeTable_ne _ _ _ hsub
  · rcases bind_error_impossible_cases h with hsub | ⟨c, -, h⟩
    · exact Bits.Cursor.skip_ne _ _ hsub
    · cases h

/-- The dictionary table check cannot return `.impossible`. -/
theorem Dictionary.checked_ne (id : Nat) (content : ByteArray)
    (huffmanTable : Option Huffman.Table)
    (seqTables : Option Sequences.Tables) (reps : Execution.Reps)
    (isFormatted : Bool) :
    Dictionary.checked id content huffmanTable seqTables reps
        isFormatted ≠ .error .impossible := by
  unfold Dictionary.checked
  split
  · simp
  · simp

/-- A dictionary parse cannot return `.impossible`. -/
theorem Dictionary.parseDictionary_ne (cfg : DecoderConfig)
    (bytes : ByteArray) :
    Dictionary.parseDictionary cfg bytes ≠ .error .impossible := by
  intro h
  simp only [Dictionary.parseDictionary] at h
  by_cases hsize : bytes.size < 8
  · rw [if_pos hsize] at h
    cases h
  · rw [if_neg hsize] at h
    rcases bind_error_impossible_cases h with hsub | ⟨p, -, h⟩
    · exact Bits.Cursor.readUIntLE_ne _ _ hsub
    · obtain ⟨magic, cursor⟩ := p
      by_cases hmagic : (magic != 0xEC30A437) = true
      · rw [if_pos hmagic] at h
        cases h
      · rw [if_neg hmagic] at h
        rcases bind_error_impossible_cases h with hsub | ⟨p, -, h⟩
        · exact Bits.Cursor.readUIntLE_ne _ _ hsub
        · obtain ⟨dictId, cursor⟩ := p
          rcases bind_error_impossible_cases h with hsub | ⟨p, -, h⟩
          · exact Huffman.decodeHeader_ne _ _ hsub
          · obtain ⟨table, cursor⟩ := p
            rcases bind_error_impossible_cases h with hsub | ⟨p, -, h⟩
            · exact Dictionary.readFse_ne _ _ hsub
            · obtain ⟨offsetTable, cursor⟩ := p
              rcases bind_error_impossible_cases h with hsub | ⟨p, -, h⟩
              · exact Dictionary.readFse_ne _ _ hsub
              · obtain ⟨matchTable, cursor⟩ := p
                rcases bind_error_impossible_cases h with hsub | ⟨p, -, h⟩
                · exact Dictionary.readFse_ne _ _ hsub
                · obtain ⟨litTable, cursor⟩ := p
                  rcases bind_error_impossible_cases h with hsub | ⟨p, -, h⟩
                  · exact Bits.Cursor.readUIntLE_ne _ _ hsub
                  · obtain ⟨r1, cursor⟩ := p
                    rcases bind_error_impossible_cases h with hsub | ⟨p, -, h⟩
                    · exact Bits.Cursor.readUIntLE_ne _ _ hsub
                    · obtain ⟨r2, cursor⟩ := p
                      rcases bind_error_impossible_cases h with hsub | ⟨p, -, h⟩
                      · exact Bits.Cursor.readUIntLE_ne _ _ hsub
                      · obtain ⟨r3, cursor⟩ := p
                        by_cases hreps : ([r1, r2, r3].any
                            (fun r => r == 0 || r > cursor.rest.size)) = true
                        · rw [if_pos hreps] at h
                          simp only [throw_eq_error, Bind.bind,
                            Except.bind] at h
                          cases h
                        · rw [if_neg hreps] at h
                          exact Dictionary.checked_ne _ _ _ _ _ _ h

/-- Resolving a decode dictionary cannot return `.impossible`:
a parsed dictionary returns itself, and a bytes dictionary
either parses (never to `.impossible`) or stops with the parse
error. -/
theorem DecodeDictionary.resolve_ne (cfg : DecoderConfig)
    (dict : DecodeDictionary) :
    dict.resolve cfg ≠ .error .impossible := by
  cases dict with
  | parsed d => simp [DecodeDictionary.resolve]
  | bytes b =>
    simpa [DecodeDictionary.resolve] using
      Dictionary.parseDictionary_ne cfg b

theorem decodeNextFrame_ne (cfg : DecoderConfig)
    (dict : DecodeDictionary)
    (cursor : Bits.Cursor) :
    decodeNextFrame cfg dict cursor ≠ .error .impossible := by
  intro h
  simp only [decodeNextFrame] at h
  rcases bind_error_impossible_cases h with hsub | ⟨pm, hsub, h⟩
  · exact Bits.Cursor.readUIntLE_ne _ _ hsub
  · obtain ⟨magic, cursor1⟩ := pm
    by_cases hskip : ((Frame.skippableMagicLow ≤ magic &&
        magic ≤ Frame.skippableMagicHigh) = true)
    · rw [ite_eq_left hskip] at h
      rcases bind_error_impossible_cases h with hsub | ⟨ps, hsub, h⟩
      · exact Bits.Cursor.readUIntLE_ne _ _ hsub
      · rcases bind_error_impossible_cases h with hsub | ⟨pc, hsub, h⟩
        · exact Bits.Cursor.skip_ne _ _ hsub
        · cases h
    · rw [ite_eq_right hskip] at h
      rcases bind_error_impossible_cases h with hsub | ⟨resolved, -, h⟩
      · exact DecodeDictionary.resolve_ne cfg dict hsub
      · by_cases hmagic : (magic != Frame.zstdMagic) = true
        · rw [ite_eq_left hmagic] at h
          exact throw_ne_impossible (by decide) h
        · rw [ite_eq_right hmagic] at h
          exact Frame.decodeFrameAfterMagic_ne cfg resolved
            cursor1 h

/-- A successful frame step keeps the same input bytes, consumes
at least the 8 bytes of magic and size, and stays within the
input. -/
theorem decodeNextFrame_ok (cfg : DecoderConfig)
    (dict : DecodeDictionary)
    (cursor : Bits.Cursor)
    {output : Array UInt8} {cursor' : Bits.Cursor}
    (h : decodeNextFrame cfg dict cursor = .ok (output, cursor')) :
    cursor'.bytes = cursor.bytes ∧
      cursor.pos + 8 ≤ cursor'.pos ∧
      cursor'.pos ≤ cursor.bytes.size := by
  simp only [decodeNextFrame] at h
  rcases bind_ok_cases h with ⟨pm, hm, h⟩
  obtain ⟨magic, cursor1⟩ := pm
  have hpos1 : cursor1.pos = cursor.pos + 4 :=
    congrArg Bits.Cursor.pos (Bits.Cursor.readUIntLE_ok hm)
  have hby1 : cursor1.bytes = cursor.bytes := by
    rw [Bits.Cursor.readUIntLE_ok hm]
  have hsize1 : cursor1.bytes.size = cursor.bytes.size :=
    congrArg ByteArray.size hby1
  by_cases hskip : ((Frame.skippableMagicLow ≤ magic &&
      magic ≤ Frame.skippableMagicHigh) = true)
  · rw [ite_eq_left hskip] at h
    rcases bind_ok_cases h with ⟨ps, hs, h⟩
    obtain ⟨size, cursor2⟩ := ps
    have hpos2 : cursor2.pos = cursor1.pos + 4 :=
      congrArg Bits.Cursor.pos (Bits.Cursor.readUIntLE_ok hs)
    have hby2 : cursor2.bytes = cursor1.bytes := by
      rw [Bits.Cursor.readUIntLE_ok hs]
    have hle2 : 4 ≤ cursor1.bytes.size - cursor1.pos :=
      Bits.Cursor.readUIntLE_ok_le hs
    have hsize2 : cursor2.bytes.size = cursor.bytes.size :=
      congrArg ByteArray.size (hby2.trans hby1)
    rcases bind_ok_cases h with ⟨pc, hsk2, h⟩
    have hpos3 : pc.pos = cursor2.pos + size :=
      congrArg Bits.Cursor.pos (Bits.Cursor.skip_ok hsk2)
    have hby3 : pc.bytes = cursor2.bytes := by
      rw [Bits.Cursor.skip_ok hsk2]
    have hle3 : size ≤ cursor2.bytes.size - cursor2.pos :=
      Bits.Cursor.skip_ok_le hsk2
    have hsize3 : pc.bytes.size = cursor.bytes.size :=
      congrArg ByteArray.size (hby3.trans (hby2.trans hby1))
    cases h
    have hup2 : cursor2.pos ≤ cursor2.bytes.size := by omega
    exact ⟨hby3.trans (hby2.trans hby1), by omega, by omega⟩
  · rw [ite_eq_right hskip] at h
    rcases bind_ok_cases h with ⟨resolved, -, h⟩
    by_cases hmagic : (magic != Frame.zstdMagic) = true
    · rw [ite_eq_left hmagic] at h
      simp only [throw_eq_error] at h
      cases h
    · rw [ite_eq_right hmagic] at h
      obtain ⟨hby, hpos, hle⟩ :=
        Frame.decodeFrameAfterMagic_ok cfg resolved cursor1 h
      exact ⟨hby.trans hby1, by omega, by omega⟩

/-- The multi-frame decoder never returns `.impossible` for
any decode dictionary. Each accepted frame consumes at least
8 bytes, so `input.size + 1` passes of the frame loop must
reach the end of the input. -/
theorem decodeFrames_never_impossible (cfg : DecoderConfig)
    (dict : DecodeDictionary)
    (input : ByteArray) :
    decodeFrames cfg dict input ≠ .error .impossible := by
  rw [Monotonicity.decodeFrames_forIn]
  by_cases hemp : input.isEmpty = true
  · simp only [hemp, if_true]
    by_cases hs : cfg.strict = true
    · simp only [hs, if_true]
      intro h
      cases h
    · simp only [hs, if_false]
      intro h
      cases h
  · simp only [hemp, if_false]
    simp only [Std.Legacy.Range.forIn_eq_forIn_range']
    dsimp only [Std.Legacy.Range.size]
    rw [show (input.size + 1 - 0 + 1 - 1) / 1 =
      input.size + 1 by omega]
    obtain ⟨hne, hfin⟩ := forIn_preserves_ne
      (init := (none, #[], { bytes := input, pos := 0 }))
      (xs := List.range' 0 (input.size + 1) 1)
      (P := fun as st =>
        st.2.2.bytes = input ∧
        (st.1 = none → 8 * (input.size + 1 - as.length) ≤
          st.2.2.pos) ∧
        (st.1 = none → st.2.2.pos ≤ input.size ∨
          (st.2.2.pos = 0 ∧ as.length = input.size + 1)) ∧
        (st.1 = none ∨ as.length = 0))
      (step := fun _ st => Monotonicity.frameStep cfg dict st)
      (by
        intro a as st hP
        obtain ⟨hbytes, hcount, hbound, hne0⟩ := hP
        simp only [List.length_cons] at hcount hbound hne0
        have hstnone : st.1 = none := by
          cases hne0 with
          | inl hh => exact hh
          | inr hh => omega
        have hcount0 := hcount hstnone
        have hsize0 : st.2.2.bytes.size = input.size :=
          congrArg ByteArray.size hbytes
        refine ⟨?_, ?_, ?_⟩
        · intro h
          simp only [Monotonicity.frameStep] at h
          by_cases hend : st.2.2.atEnd = true
          · rw [ite_eq_left hend] at h
            cases h
          · rw [ite_eq_right hend] at h
            rcases bind_error_impossible_cases h with
              hsub | ⟨p, hdec, h⟩
            · exact decodeNextFrame_ne cfg dict _ hsub
            · cases h
        · intro b' hb
          simp only [Monotonicity.frameStep] at hb
          by_cases hend : st.2.2.atEnd = true
          · rw [ite_eq_left hend] at hb
            simp only [Except.pure_ok] at hb
            cases hb
          · rw [ite_eq_right hend] at hb
            rcases bind_ok_cases hb with ⟨p, hdec, h⟩
            obtain ⟨frameOutput, cursor''⟩ := p
            have hdnOk := decodeNextFrame_ok cfg dict
              st.2.2 hdec
            obtain ⟨hby', hpos8, hposle⟩ := hdnOk
            simp only [Except.pure_ok, Except.ok.injEq] at h
            cases h
            dsimp only
            exact ⟨hby'.trans hbytes, fun _ => by omega,
              fun _ => Or.inl (by omega), Or.inl rfl⟩
        · intro b' hb
          simp only [Monotonicity.frameStep] at hb
          by_cases hend : st.2.2.atEnd = true
          · rw [ite_eq_left hend] at hb
            simp only [Except.pure_ok, Except.ok.injEq] at hb
            cases hb
            dsimp only
            exact ⟨hbytes, fun hh => by simp at hh,
              fun hh => by simp at hh, Or.inr rfl⟩
          · rw [ite_eq_right hend] at hb
            rcases bind_ok_cases hb with ⟨p, hdec, h⟩
            cases h)
      (by
        refine ⟨rfl, fun _ => by simp [List.length_range'],
          fun _ => Or.inr ⟨rfl, List.length_range'⟩, Or.inl rfl⟩)
    intro h
    rcases bind_error_impossible_cases h with hsub | ⟨st, hsub, h⟩
    · exact hne hsub
    · have hP := hfin st hsub
      obtain ⟨slot, outp, curs⟩ := st
      cases slot with
      | some r =>
        cases h
      | none =>
        simp only [throw_eq_error] at h
        obtain ⟨-, hcount, hbound, -⟩ := hP
        have hcount0 := hcount rfl
        have hbound0 := hbound rfl
        simp only [List.length_nil] at hcount0 hbound0
        omega

/-- The whole-input decoder never returns `.impossible` for
any decode dictionary. -/
theorem decode_never_impossible (cfg : DecoderConfig)
    (dict : DecodeDictionary)
    (input : ByteArray) :
    decode cfg input dict ≠ .error .impossible :=
  decodeFrames_never_impossible cfg dict input

/-- The strict decoder never returns `.impossible`. -/
theorem decodeStrict_never_impossible (input : ByteArray) :
    decodeStrict input ≠ .error .impossible :=
  decode_never_impossible strictestConfig
    (.parsed Dictionary.empty) input

end Zstd.Proofs
