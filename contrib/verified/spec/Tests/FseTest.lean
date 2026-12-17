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

-- A description that ends exactly at a byte boundary (RFC 8878
-- §4.1.1). The two bytes `00 3e` hold a five-bit table with
-- probabilities [-1, 30, -1]. The last probability is a small
-- value, and it ends at bit 16. A read of the full field first
-- would ask for a seventeenth bit that the format does not use.
example : (match Zstd.Fse.decodeTable
    { bytes := ⟨#[0x00, 0x3E]⟩, bitPos := 0, stream := .sequences } 9 35 with
  | .ok (.normal 5 entries, reader) =>
    (reader.bitPos, reader.bytesConsumed,
      (entries.toList.map (·.symbol)).count 0,
      (entries.toList.map (·.symbol)).count 1,
      (entries.toList.map (·.symbol)).count 2)
  | _ => (0, 0, 0, 0, 0))
  = (16, 2, 1, 30, 1) := by decide +kernel

-- The extra bit is still a real bit when the value needs it.
-- With one point remaining, the low bit 1 needs the top bit,
-- and this reader ends before that bit.
example : (match Zstd.Fse.readProbability
    { bytes := ⟨#[0x80]⟩, bitPos := 7, stream := .sequences } 1 with
  | .error (.streamTruncated .sequences) => true
  | _ => false) = true := by decide +kernel

