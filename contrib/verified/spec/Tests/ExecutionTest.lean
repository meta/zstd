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
      (.window ⟨#[]⟩) ⟨#[]⟩ "ABC".toByteArray
      #[{ literalLength := 1, offsetValue := 4, matchLength := 4 }] {} with
    | .ok (out, r) => (out, r.repeatOffset1, r.repeatOffset2, r.repeatOffset3)
    | .error _ => (#[], 999, 0, 0))
    = (#[65, 65, 65, 65, 65, 66, 67], 1, 1, 4) := by decide +kernel
example : (match Execution.executeSequences strictestConfig 1024 1024
      (.window ⟨#[]⟩) ⟨#[]⟩ "A".toByteArray
      #[{ literalLength := 1, offsetValue := 1, matchLength := 3 }] {} with
    | .ok (out, r) => (out, r.repeatOffset1, r.repeatOffset2, r.repeatOffset3)
    | .error _ => (#[], 999, 0, 0))
    = (#[65, 65, 65, 65], 1, 4, 8) := by decide +kernel
example : (match Execution.executeSequences strictestConfig 1024 1024
      (.window ⟨#[]⟩) ⟨#[]⟩ "A".toByteArray
      #[{ literalLength := 1, offsetValue := 10, matchLength := 3 }] {} with
    | .error .offsetTooLarge => true | _ => false)
    = true := by decide +kernel
example : (match Execution.executeSequences strictestConfig 1024 1024
      (.window ⟨#[]⟩) ⟨#[]⟩ "AB".toByteArray #[] {} with
    | .ok (out, r) => (out, r.repeatOffset1, r.repeatOffset2, r.repeatOffset3)
    | .error _ => (#[], 999, 0, 0))
    = (#[65, 66], 1, 4, 8) := by decide +kernel

/-! ## Block decoding -/

