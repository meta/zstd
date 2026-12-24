/-
# History and offset lemmas

View arithmetic lives here so the executor proofs don't have
to repeat it. Each lookup gets one characterization against
`History.logicalBytes`, and `History.forBlock` gets equations
for its logical bytes, its retained size, and its decoded
size, which is what a proof relating a spec history to C
segments needs.
-/

import Zstd.Execution

namespace Zstd

theorem History.View.length_toList (v : History.View) :
    v.toList.length = v.length := by
  have h := v.valid
  simp [History.View.toList]
  omega

theorem History.View.toList_ofByteArray (bytes : ByteArray) :
    (History.View.ofByteArray bytes).toList = bytes.data.toList := by
  simp only [History.View.ofByteArray, History.View.toList, List.drop_zero]
  exact List.take_of_length_le
    (by rw [Array.length_toList]; exact Nat.le_refl _)

theorem History.View.toList_takeLast (v : History.View) (n : Nat) :
    (v.takeLast n).toList = v.toList.drop (v.length - n) := by
  simp only [History.View.takeLast, History.View.toList,
    List.drop_take, List.drop_drop]
  congr 1 <;> omega

theorem History.size_logicalBytes (h : History) :
    h.size = h.logicalBytes.length := by
  simp [History.size, History.logicalBytes, History.View.length_toList]

/-- What `forBlock` retains, as logical bytes: the dictionary
plus the output below the guard, and the last window of
output past it. -/
theorem History.logicalBytes_forBlock (dict : ByteArray)
    (output : Array UInt8) (windowSize : Nat) :
    (History.forBlock dict output windowSize).logicalBytes =
      if output.size = 0 ∨ output.size < windowSize then
        dict.data.toList ++ output.toList
      else
        output.toList.drop (output.size - windowSize) := by
  unfold History.forBlock
  by_cases hg : output.size = 0 ∨ output.size < windowSize
  · rw [ite_eq_left hg, ite_eq_left hg]
    simp [History.logicalBytes, History.View.toList_ofByteArray]
  · rw [ite_eq_right hg, ite_eq_right hg]
    simp only [History.logicalBytes, History.View.toList_takeLast,
      History.View.toList_ofByteArray]
    rfl

/-- The retained size of a block's history. Past the guard
it's exactly the window, since the output has reached it. -/
theorem History.forBlock_size (dict : ByteArray)
    (output : Array UInt8) (windowSize : Nat) :
    (History.forBlock dict output windowSize).size =
      if output.size = 0 ∨ output.size < windowSize then
        dict.size + output.size
      else
        windowSize := by
  unfold History.forBlock History.size
  by_cases hg : output.size = 0 ∨ output.size < windowSize
  · rw [ite_eq_left hg, ite_eq_left hg]
    rfl
  · rw [ite_eq_right hg, ite_eq_right hg]
    show 0 + min windowSize output.size = windowSize
    omega

/-- A block's history records all the output before it,
whether clipping retained that output or not. -/
theorem History.forBlock_decodedSize (dict : ByteArray)
    (output : Array UInt8) (windowSize : Nat) :
    (History.forBlock dict output windowSize).decodedSize =
      output.size := by
  unfold History.forBlock
  by_cases hg : output.size = 0 ∨ output.size < windowSize
  · rw [ite_eq_left hg]
  · rw [ite_eq_right hg]

/-- A history lookup, stated against the logical bytes alone. -/
theorem History.byteFromEnd?_logicalBytes {h : History} {k : Nat}
    (h1 : 1 ≤ k) (h2 : k ≤ h.size) :
    h.byteFromEnd? k =
      h.logicalBytes[h.logicalBytes.length - k]? := by
  have hlen : h.logicalBytes.length =
      h.older.length + h.newer.length := by
    rw [← History.size_logicalBytes]; rfl
  rw [hlen]
  unfold History.byteFromEnd? History.logicalBytes
  have hg : ¬ (k = 0 ∨ h.size < k) := by omega
  rw [ite_eq_right hg, List.getElem?_append,
    History.View.length_toList]
  by_cases hk : k ≤ h.newer.length
  · rw [ite_eq_left hk]
    have hidx : ¬ h.older.length + h.newer.length - k <
        h.older.length := by omega
    rw [ite_eq_right hidx]
    have e : h.older.length + h.newer.length - k -
        h.older.length = h.newer.length - k := by omega
    rw [e]
    simp only [History.View.toList, List.getElem?_take,
      show h.newer.length - k < h.newer.length by omega,
      ite_true, List.getElem?_drop]
    have e' : h.newer.start + (h.newer.length - k) =
        h.newer.start + h.newer.length - k := by omega
    rw [e', Array.getElem?_toList]
    rfl
  · rw [ite_eq_right hk]
    have hsize : h.size = h.older.length + h.newer.length := rfl
    have hidx : h.older.length + h.newer.length - k <
        h.older.length := by omega
    rw [ite_eq_left hidx]
    simp only [History.View.toList, List.getElem?_take, hidx,
      ite_true, List.getElem?_drop]
    have e : h.older.start +
          (h.older.length + h.newer.length - k) =
        h.older.start + h.older.length -
          (k - h.newer.length) := by omega
    rw [e, Array.getElem?_toList]
    rfl

/-- The offset check, stated as a condition on sizes alone. -/
theorem Execution.checkOffset_ok_iff {cfg : DecoderConfig}
    {offset windowSize retainedSize decodedSize : Nat} :
    Execution.checkOffset cfg offset windowSize retainedSize
          decodedSize =
        .ok () ↔
      offset ≠ 0 ∧ offset ≤ retainedSize ∧
        ¬ (cfg.strict = true ∧ windowSize < offset ∧
          windowSize ≤ decodedSize) := by
  unfold Execution.checkOffset
  by_cases h0 : offset = 0
  · simp [h0, Bind.bind, Except.bind]
  have h0' : (offset == 0) = false := by simp [h0]
  by_cases h1 : retainedSize < offset
  · simp [h0, h0', h1, Bind.bind, Except.bind,
      show ¬ offset ≤ retainedSize by omega]
  · by_cases h2 : (cfg.strict && windowSize < offset &&
        windowSize <= decodedSize) = true
    · simp only [Bool.and_eq_true, decide_eq_true_eq] at h2
      simp [h0', h1, h2.1.1, h2.1.2, h2.2]
    · have h2' : ¬ (cfg.strict = true ∧ windowSize < offset ∧
            windowSize ≤ decodedSize) := by
        intro h
        apply h2
        simp [h.1, h.2.1, h.2.2]
      simp [h0, h0', h1, h2, h2', Except.pure_ok, show offset ≤ retainedSize by omega]

/-- A match lookup, stated against the logical history joined
to the block output. The split between the block output and
the two history views is resolved here and nowhere else in a
proof. -/
theorem Execution.matchByte?_logicalBytes {history : History}
    {output : Array UInt8} {offset : Nat}
    (_h1 : 1 ≤ offset)
    (h2 : offset ≤ history.size + output.size) :
    Execution.matchByte? history output offset =
      (history.logicalBytes ++ output.toList)[
        (history.logicalBytes ++ output.toList).length - offset]? := by
  have hlen : (history.logicalBytes ++ output.toList).length =
      history.size + output.size := by
    simp [History.size_logicalBytes]
  unfold Execution.matchByte?
  rw [hlen, List.getElem?_append]
  have hhist : history.logicalBytes.length = history.size :=
    (History.size_logicalBytes history).symm
  rw [hhist]
  by_cases hk : offset ≤ output.size
  · rw [ite_eq_left hk]
    have hidx : ¬ history.size + output.size - offset <
        history.size := by omega
    rw [ite_eq_right hidx]
    have e : history.size + output.size - offset - history.size =
        output.size - offset := by omega
    rw [e, Array.getElem?_toList]
  · rw [ite_eq_right hk]
    have hidx : history.size + output.size - offset <
        history.size := by omega
    rw [ite_eq_left hidx,
      History.byteFromEnd?_logicalBytes (by omega) (by omega),
      hhist]
    have e : history.size - (offset - output.size) =
        history.size + output.size - offset := by omega
    rw [e]

/-- A checked match lookup always finds a byte. -/
theorem Execution.matchByte?_ne_none {history : History}
    {output : Array UInt8} {offset : Nat}
    (h1 : 1 ≤ offset)
    (h2 : offset ≤ history.size + output.size) :
    Execution.matchByte? history output offset ≠ none := by
  rw [Execution.matchByte?_logicalBytes h1 h2]
  simp only [ne_eq, List.getElem?_eq_none_iff]
  have hlen : (history.logicalBytes ++ output.toList).length =
      history.size + output.size := by
    simp [History.size_logicalBytes]
  omega

end Zstd
