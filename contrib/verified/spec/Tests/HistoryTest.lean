/- Tests for `Zstd.History`: `History.forBlock` at its
boundaries, since it's the only way a frame builds a history.
Compiling this file runs the tests. -/
import Zstd.History

open Zstd

def history (output : String) (windowSize : Nat := 4) : History :=
  History.forBlock "0123456789".toByteArray output.toByteArray.data windowSize

def logicalIs (h : History) (s : String) : Bool :=
  h.logicalBytes == s.toByteArray.data.toList && h.size == s.length

-- The guard keeps the whole dictionary below a window, including
-- a zero window with nothing decoded. At or past the window, only
-- the last window of output remains.
example : (logicalIs (history "ab") "0123456789ab" &&
    logicalIs (history "" 0) "0123456789" &&
    logicalIs (history "abcd") "abcd" &&
    logicalIs (history "abcdefgh") "efgh" &&
    logicalIs (history "ab" 0) "") = true := by decide +kernel

-- The decoded size counts all the output before the block, so past
-- the window it's larger than the retained size. A zero window
-- doesn't reset it.
example : ((history "" 0).decodedSize == 0 &&
    (history "abcdefgh").decodedSize == 8 &&
    (history "abcdefgh").size == 4 &&
    (history "ab" 0).decodedSize == 2) = true := by decide +kernel

-- Lookups across the dictionary boundary, at the ends of a tail
-- view, and outside the history.
example : (let below := history "ab"
    let past := history "abcdefgh"
    below.byteFromEnd? 1 == some 'b'.toUInt8 &&
    below.byteFromEnd? 3 == some '9'.toUInt8 &&
    below.byteFromEnd? 12 == some '0'.toUInt8 &&
    past.byteFromEnd? 1 == some 'h'.toUInt8 &&
    past.byteFromEnd? 4 == some 'e'.toUInt8 &&
    past.byteFromEnd? 0 == none &&
    past.byteFromEnd? 5 == none) = true := by decide +kernel
