/- Tests for `Zstd.Fse`: accuracy log, distributions, table building. Compiling this file runs the tests. -/
import Zstd

set_option maxRecDepth 100000

example : Zstd.Fse.highestBit 0 = 0 := rfl
example : Zstd.Fse.highestBit 1 = 0 := rfl
example : Zstd.Fse.highestBit 255 = 7 := rfl
example : Zstd.Fse.highestBit 256 = 8 := rfl

example : Zstd.Fse.probPoints [2, 1, 1] = 4 := rfl
example : Zstd.Fse.probPoints [-1, 3, 2] = 6 := rfl
example : Zstd.Fse.probPoints [] = 0 := rfl

example : (match Zstd.Fse.buildTable [16, 16] 5 with
    | .ok t => (t.accuracyLog, t.isWellFormed) | .error _ => (0, false))
    = (5, true) := by decide +kernel
example : (match Zstd.Fse.buildTable [16, 16, 16, 16] 6 with
    | .ok t => t.isWellFormed | .error _ => false)
    = true := by decide +kernel
example : (match Zstd.Fse.buildTable [32] 5 with
    | .error .badDistribution => true | _ => false) = true := by decide +kernel
example : (match Zstd.Fse.buildTable [1] 5 with
    | .error .badDistribution => true | _ => false) = true := by decide +kernel
example : (match Zstd.Fse.buildTable [16, 16] 4 with
    | .error .badDistribution => true | _ => false) = true := by decide +kernel
example : (Zstd.Fse.Table.rle 65).accuracyLog = 0 := rfl
example : (Zstd.Fse.Table.rle 65).entry 99
    = .ok { symbol := 65, numBits := 0, baseline := 0 } := rfl

