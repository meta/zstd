/- Tests for `Zstd.Execution`: offset resolution and sequence execution. Compiling this file runs the tests. -/
import Zstd

set_option maxRecDepth 100000

open Zstd

example : (match Execution.resolveOffset {} 5 10 with
    | .ok (n, r) => (n, r.repeatOffset1, r.repeatOffset2, r.repeatOffset3)
    | .error _ => (999, 0, 0, 0)) = (7, 7, 1, 4) := by decide +kernel
example : (match Execution.resolveOffset {} 5 1 with
    | .ok (n, r) => (n, r.repeatOffset1, r.repeatOffset2, r.repeatOffset3)
    | .error _ => (999, 0, 0, 0)) = (1, 1, 4, 8) := by decide +kernel
example : (match Execution.resolveOffset {} 5 2 with
    | .ok (n, r) => (n, r.repeatOffset1, r.repeatOffset2, r.repeatOffset3)
    | .error _ => (999, 0, 0, 0)) = (4, 4, 1, 8) := by decide +kernel
example : (match Execution.resolveOffset {} 0 1 with
    | .ok (n, r) => (n, r.repeatOffset1, r.repeatOffset2, r.repeatOffset3)
    | .error _ => (999, 0, 0, 0)) = (4, 4, 1, 8) := by decide +kernel
example : (match Execution.resolveOffset {} 5 0 with
    | .error .offsetValueZero => true | _ => false)
    = true := by decide +kernel

/-! ## Sequence execution -/

example : (match Execution.executeSequences strictestConfig 1024 1024
      (History.forBlock ⟨#[]⟩ #[] 1024) "ABC".toByteArray
      #[{ literalLength := 1, offsetValue := 4, matchLength := 4 }] {} with
    | .ok (out, r) => (out, r.repeatOffset1, r.repeatOffset2, r.repeatOffset3)
    | .error _ => (#[], 999, 0, 0))
    = (#[65, 65, 65, 65, 65, 66, 67], 1, 1, 4) := by decide +kernel
example : (match Execution.executeSequences strictestConfig 1024 1024
      (History.forBlock ⟨#[]⟩ #[] 1024) "A".toByteArray
      #[{ literalLength := 1, offsetValue := 1, matchLength := 3 }] {} with
    | .ok (out, r) => (out, r.repeatOffset1, r.repeatOffset2, r.repeatOffset3)
    | .error _ => (#[], 999, 0, 0))
    = (#[65, 65, 65, 65], 1, 4, 8) := by decide +kernel
example : (match Execution.executeSequences strictestConfig 1024 1024
      (History.forBlock ⟨#[]⟩ #[] 1024) "A".toByteArray
      #[{ literalLength := 1, offsetValue := 10, matchLength := 3 }] {} with
    | .error .offsetTooLarge => true | _ => false)
    = true := by decide +kernel
example : (match Execution.executeSequences strictestConfig 1024 1024
      (History.forBlock ⟨#[]⟩ #[] 1024) "AB".toByteArray #[] {} with
    | .ok (out, r) => (out, r.repeatOffset1, r.repeatOffset2, r.repeatOffset3)
    | .error _ => (#[], 999, 0, 0))
    = (#[65, 66], 1, 4, 8) := by decide +kernel

/-! ## Offset boundaries

The two modes at a 4-byte window. Histories come only from
`History.forBlock`, since that's what decides which states a
block can start in. Each run has one sequence: all the literals,
then a 3-byte match at the given offset value. -/

def clipHistory (output : String) (dict : String := "0123456789") : History :=
  History.forBlock dict.toByteArray output.toByteArray.data 4

def clip (cfg : DecoderConfig) (history : History) (literals : String)
    (offsetValue : Nat) (expected : Except DecodeError String)
    (reps : Execution.Reps := {}) : Bool :=
  match Execution.executeSequences cfg 4 1024 history literals.toByteArray
      #[{ literalLength := literals.length, offsetValue, matchLength := 3 }] reps,
    expected with
  | .ok (out, _), .ok s => out == s.toByteArray.data
  | .error e, .error e' => e == e'
  | _, _ => false

-- The crossing block. Two literals leave 3 bytes before the match,
-- so the dictionary exemption applies; three leave 4, and strict
-- mode refuses the same offset although the dictionary is still in
-- the history. Non-strict accepts it.
example : (let h := clipHistory "a"
    clip strictestConfig h "XY" 9 (.ok "XY789") &&
    clip strictestConfig h "XYZ" 9 (.error .offsetBeyondWindow) &&
    clip loosestConfig h "XYZ" 9 (.ok "XYZ89a")) = true := by decide +kernel

-- A block starting at the window has only the output. The whole
-- retained history plus its literal is reachable in non-strict
-- mode and past the window in strict mode, the exact window is
-- fine, and reaching the dropped dictionary -- directly or through
-- a repeat offset -- is too large rather than beyond-window.
example : (let h := clipHistory "abcd"
    clip loosestConfig h "X" 8 (.ok "Xabc") &&
    clip strictestConfig h "X" 8 (.error .offsetBeyondWindow) &&
    clip strictestConfig h "X" 7 (.ok "Xbcd") &&
    clip strictestConfig h "X" 9 (.error .offsetTooLarge) &&
    clip loosestConfig h "X" 1 (.error .offsetTooLarge)
      { repeatOffset1 := 8 }) = true := by decide +kernel

-- No dictionary: two windows of output retain only the last one.
example : (let h := clipHistory "abcdefgh" ""
    clip loosestConfig h "XY" 9 (.ok "XYefg") &&
    clip strictestConfig h "XY" 9 (.error .offsetBeyondWindow)) = true := by
  decide +kernel

-- Zero fails before the size tests.
example : Execution.checkOffset strictestConfig 0 4 0 4 =
    .error .offsetZero := rfl

/-! ## Block decoding -/

