/-
# Bits

Backward bitstreams (RFC 8878 §§3.1.1.3.2.1.2, 4.2.2) are read from the
end: the last byte carries a single end-mark `1` bit above the
useful bits, followed by zero padding, so the useful stream is
found by skipping the zero bits and that first `1`. Multi-byte
header fields go the other way and are little-endian.

This module provides both directions, plus a byte `Cursor` for the
(majority) byte-oriented parts of the format. Readers are small
immutable records; each read returns the value and the next reader,
in the style of the educational decoder's stream types.
-/

import Zstd.Basic

namespace Zstd.Bits

/-- Extract `size` bits of `value` starting at bit `offset`:
`(value >>> offset) &&& (2 ^ size - 1)`. This is the packed-field
access used by the byte-aligned headers. -/
def bitField (value offset size : Nat) : Nat :=
  (value >>> offset) &&& ((1 <<< size) - 1)

/-- Bit `i` of `data`, numbering from the LSB of byte 0, then
LSB-first per byte: 0 or 1, and 0 past the end. -/
def bitAt (data : ByteArray) (i : Nat) : Nat :=
  match data[i / 8]? with
  | some byte => (byte.toNat >>> (i % 8)) % 2
  | none => 0

/-- The `count` bits of `data` starting at bit `first`, as a
little-endian value: bit `first` is the value's least-significant
bit, and bits past the end read as 0. -/
def bitFieldAt (data : ByteArray) (first : Nat) : (count : Nat) → Nat
  | 0 => 0
  | count + 1 => bitAt data first + 2 * bitFieldAt data (first + 1) count

/-- Byte cursor over the input. `pos` is a byte index into `bytes`;
reads return the value together with the advanced cursor. Indexing
the byte array is constant-time, and a read copies only the bytes
it returns. -/
structure Cursor where
  bytes : ByteArray
  pos : Nat := 0
  deriving Inhabited

namespace Cursor

def remaining (cursor : Cursor) : Nat := cursor.bytes.size - cursor.pos

def atEnd (cursor : Cursor) : Bool := decide (cursor.remaining = 0)

/-- The byte at the cursor, without advancing: `none` at the end
of the input. -/
def peekByte (cursor : Cursor) : Option UInt8 := cursor.bytes[cursor.pos]?

def readByte (cursor : Cursor) : DecodeResult (UInt8 × Cursor) :=
  match cursor.bytes[cursor.pos]? with
  | some b => .ok (b, { cursor with pos := cursor.pos + 1 })
  | none => .error .truncated

/-- Read `n` bytes, or fail with `truncated` if too few remain. -/
def readBytes (cursor : Cursor) (n : Nat) : DecodeResult (ByteArray × Cursor) :=
  if cursor.remaining < n then .error .truncated
  else .ok (cursor.bytes.extract cursor.pos (cursor.pos + n),
    { cursor with pos := cursor.pos + n })

/-- Read `n` bytes as a little-endian natural: first byte is
least significant (`b0 + 256*b1 + ...`), computed by folding the
bytes from most significant to least. -/
def readUIntLE (cursor : Cursor) (n : Nat) : DecodeResult (Nat × Cursor) :=
  match cursor.readBytes n with
  | .error e => .error e
  | .ok (bytesRead, cursor') =>
    .ok (bytesRead.data.reverse.foldl
      (fun value byte => value * 256 + byte.toNat) 0, cursor')

def skip (cursor : Cursor) (n : Nat) : DecodeResult Cursor :=
  if cursor.remaining < n then .error .truncated
  else .ok { cursor with pos := cursor.pos + n }

/-- Bytes from `pos` to the end (the remainder of the input). -/
def rest (cursor : Cursor) : ByteArray :=
  cursor.bytes.extract cursor.pos cursor.bytes.size

end Cursor

/-- Forward bit reader, for FSE table descriptions.

`bitPos` is an absolute bit index into `bytes` (bit 0 is the LSB of
byte 0); a read of `n` bits returns them little-endian: the bit at
`bitPos` is bit 0 of the value. -/
structure ForwardBits where
  bytes : ByteArray
  bitPos : Nat := 0
  /-- Which stream this reader is reading, for error reporting. -/
  stream : StreamKind
  deriving Inhabited

namespace ForwardBits

/-- Total bits available. -/
def totalBits (r : ForwardBits) : Nat := r.bytes.size * 8

/-- Read `n` bits little-endian; fails with `truncated` past
the end. This is the forward stream of FSE table descriptions
(RFC 8878 §4.1.1): the bits starting at `bitPos`, with bit
`bitPos` as the value's least-significant bit. -/
def readBits (r : ForwardBits) (n : Nat) : DecodeResult (Nat × ForwardBits) :=
  if r.bitPos + n > r.totalBits then .error (.streamTruncated r.stream)
  else .ok (bitFieldAt r.bytes r.bitPos n, { r with bitPos := r.bitPos + n })

/-- Bytes consumed so far: the description occupies a round number of
bytes, with unused bits in the last byte (RFC 8878 §4.1.1). -/
def bytesConsumed (r : ForwardBits) : Nat := (r.bitPos + 7) / 8

end ForwardBits

/-- Backward bit reader for FSE and Huffman streams.

The reader holds the stream's original bytes plus `remaining`, the
number of useful bits not yet read. Useful bits are the bits below
the end-mark (see the module header):
numbering the stream's bits from 0 (LSB of byte 0, then LSB-first
per byte), the end-mark is the highest set bit, and bits are read
from just below it down to bit 0. So the next bit to read is the
bit at position `remaining - 1`, and reading is just a counter
moving down over the original bytes. -/
structure BackwardBits where
  bytes : ByteArray
  remaining : Nat
  /-- Which stream this reader is reading, for error reporting. -/
  stream : StreamKind
  deriving Inhabited

namespace BackwardBits

/-- Build a reader from a stream of the given kind: the useful
bits are those below the end-mark, the highest set bit of the last
byte. Fails with `missingEndMark` on an empty stream or a last
byte of `0`, which cannot contain an end-mark. -/
def fromBytes (stream : StreamKind) (bytes : ByteArray) :
    DecodeResult BackwardBits :=
  match (if bytes.size = 0 then none else bytes[bytes.size - 1]?) with
  | none =>
    -- No last byte, so no end-mark.
    .error .missingEndMark
  | some 0 =>
    -- A last byte of 0 cannot hold the end-mark bit.
    .error .missingEndMark
  | some last =>
    -- Useful bits end just below the highest set bit.
    .ok { bytes,
          remaining := (bytes.size - 1) * 8 + Nat.log2 last.toNat,
          stream }

def isExhausted (r : BackwardBits) : Bool := r.remaining == 0

/-- The next `n` bits as a value whose first bit read is the most
significant, without consuming anything. Bits past the start of
the useful bits read as `0`: when fewer than `n` bits remain,
the field is shifted up so the missing low positions read as
`0`. -/
def peekValue (r : BackwardBits) (n : Nat) : Nat :=
  let avail := min n r.remaining
  bitFieldAt r.bytes (r.remaining - avail) avail <<< (n - avail)

/-- The reader after consuming `n` bits (all of them, if fewer
remain). -/
@[always_inline]
def consume (r : BackwardBits) (n : Nat) : BackwardBits :=
  { r with remaining := r.remaining - n }

/-- Read `n` bits as a value whose first bit read is the most
significant. This matches `STREAM_read_bits` in the educational
decoder: it steps the offset down by `n` and then reads little-endian
there, so the bit just below the end-mark ends up as the top bit.
FSE state reads and Huffman codes both use this order. Fails with
`streamTruncated` if fewer than `n` bits remain. -/
def readValue (r : BackwardBits) (n : Nat) :
    DecodeResult (Nat × BackwardBits) := do
  if r.remaining < n then
    .error (.streamTruncated r.stream)
  else
    let value := r.peekValue n
    return (value, r.consume n)

/-- Like `readValue`, but bits past the end read as `0` (and are
consumed anyway). Only the FSE-compressed Huffman-weights stream
may do this: when a state update would need more bits than
remain, the extra bits are taken as 0
(RFC 8878 §4.2.1.2). -/
def readValuePad (r : BackwardBits) (n : Nat) :
    DecodeResult (Nat × BackwardBits) := do
  let value := r.peekValue n
  return (value, r.consume n)

end BackwardBits

end Zstd.Bits
