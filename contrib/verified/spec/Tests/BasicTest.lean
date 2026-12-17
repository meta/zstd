/- Tests for `Zstd.Basic`: decoder configs and history helpers. Compiling this file runs the tests. -/
import Zstd

set_option maxRecDepth 100000

example : Zstd.maxWindowLog = 31 := rfl
example : Zstd.defaultMaxWindowSize = none := rfl
example : Zstd.strictestConfig.maxWindowSize = none := rfl
example : Zstd.loosestConfig.maxWindowSize = none := rfl
example : (match Array.setOrImpossible #[10, 20] 1 99 with
    | .ok a => a.toList | .error _ => [0]) = [10, 99] := by decide +kernel
example : (match Array.setOrImpossible #[10, 20] 5 99 with
    | .error .impossible => true | _ => false) = true := by decide +kernel
example : Zstd.ExternalHistory.bytes (.window ⟨#[1, 2]⟩) = ⟨#[1, 2]⟩ := rfl
example : Zstd.strictestConfig.strict = true := rfl
example : Zstd.loosestConfig.strict = false := rfl

example : Zstd.Dictionary.empty.content = ⟨#[]⟩ := rfl
