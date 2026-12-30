/-
# History for a block

A match copies bytes from before the current block
(RFC 8878 §3.1.1.4). What it can reach depends on how much the
frame has decoded. Until the output reaches `Window_Size`,
the history is the whole dictionary followed by the output so
far, because the dictionary stays available while any of it
is in the window (RFC 8878 §5; upstream v0.4.8 entry 0.4.6).
From the first block that starts at or past the window, the
history is just the last `Window_Size` bytes of output.

`History.forBlock` builds that history as two views into
arrays the caller already holds, so it copies nothing. It
also records how much output preceded the block, since the
retained bytes don't say that once output has fallen out of
the window.
-/

namespace Zstd

/-- A range of a backing array. The view carries its own
validity proof, so a consumer doesn't need a separate
invariant just to show that a checked offset finds a byte. -/
structure History.View where
  bytes : ByteArray
  start : Nat
  length : Nat
  valid : start + length ≤ bytes.size

/-- The empty view. -/
def History.View.empty : History.View :=
  { bytes := ⟨#[]⟩, start := 0, length := 0, valid := by simp }

instance : Inhabited History.View := ⟨.empty⟩

/-- The view of a whole array. -/
def History.View.ofByteArray (bytes : ByteArray) : History.View :=
  { bytes, start := 0, length := bytes.size, valid := by simp }

/-- Keep the last `n` bytes of a view by moving its start.
The length clamps instead of assuming the view is long enough,
so the function is defined on inputs no frame produces too. -/
def History.View.takeLast (v : History.View) (n : Nat) :
    History.View where
  bytes := v.bytes
  start := v.start + (v.length - n)
  length := min n v.length
  valid := by have := v.valid; omega

/-- The bytes a view names, in chronological order. -/
def History.View.toList (v : History.View) : List UInt8 :=
  (v.bytes.data.toList.drop v.start).take v.length

/-- The history before a block. `newer` is adjacent to the
block's output, and `older` precedes it. `decodedSize` counts
all output before the block, including output no longer
retained. -/
structure History where
  older : History.View
  newer : History.View
  decodedSize : Nat

instance : Inhabited History :=
  ⟨{ older := .empty, newer := .empty, decodedSize := 0 }⟩

/-- The history for the block after `output`, given the
dictionary content and the frame's window. An empty output
keeps the dictionary even when the window is 0, which is the
guard the C clip uses too. -/
def History.forBlock (dict : ByteArray) (output : Array UInt8)
    (windowSize : Nat) : History :=
  if output.size = 0 ∨ output.size < windowSize then
    { older := .ofByteArray dict,
      newer := .ofByteArray ⟨output⟩,
      decodedSize := output.size }
  else
    { older := .empty,
      newer := (History.View.ofByteArray ⟨output⟩).takeLast
        windowSize,
      decodedSize := output.size }

/-- Retained bytes, both views together. The retained size
bounds what an offset can reach, while `decodedSize` decides
whether the dictionary is active. -/
def History.size (h : History) : Nat :=
  h.older.length + h.newer.length

/-- The retained bytes in chronological order. This is the
form proofs talk about, and the one a C decoder's segments
must concatenate to; the decode path never builds it. -/
def History.logicalBytes (h : History) : List UInt8 :=
  h.older.toList ++ h.newer.toList

/-- The byte `k` bytes back from the end of the history, so
`k = 1` is the last byte, or `none` when `k` doesn't name a
retained byte. The executor reaches this only for offsets
that pass the current block's output. -/
@[inline] def History.byteFromEnd? (h : History) (k : Nat) :
    Option UInt8 :=
  if k = 0 ∨ h.size < k then
    none
  else if k ≤ h.newer.length then
    h.newer.bytes[h.newer.start + h.newer.length - k]?
  else
    h.older.bytes[h.older.start + h.older.length -
      (k - h.newer.length)]?

end Zstd
