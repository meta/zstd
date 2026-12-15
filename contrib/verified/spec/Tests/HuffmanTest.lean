/- Tests for `Zstd.Huffman`: building tables from weights. Compiling this file runs the tests. -/
import Zstd

set_option maxRecDepth 100000

example : (match Zstd.Huffman.buildFromWeights [1, 1] 11 with
    | .ok t => (t.maxNumBits, t.entries.size, t.isWellFormed)
    | .error _ => (0, 0, false)) = (2, 4, true) := by decide +kernel
example : (match Zstd.Huffman.buildFromWeights [2, 1, 1] 11 with
    | .ok t => (t.maxNumBits, t.entries.size, t.isWellFormed)
    | .error _ => (0, 0, false)) = (3, 8, true) := by decide +kernel
example : (match Zstd.Huffman.buildFromWeights [7] 11 with
    | .error .noWeightOneSymbol => true | _ => false)
    = true := by decide +kernel
example : (match Zstd.Huffman.buildFromWeights [] 11 with
    | .error .emptyWeights => true | _ => false)
    = true := by decide +kernel
example : (match Zstd.Huffman.buildFromWeights [1] 11 with
    | .ok t => t.isWellFormed | .error _ => false)
    = true := by decide +kernel
