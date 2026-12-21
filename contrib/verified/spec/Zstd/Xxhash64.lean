/-
# XXH64

Zstd's content checksum uses XXH64 with seed 0; the stored value
is the low 4 bytes, little-endian (RFC 8878 §3.1.1). This
module follows the XXH64 algorithm description in the
`xxhash_spec.md` document in the xxHash repository: input is
processed in 32-byte stripes through four 64-bit accumulators,
all arithmetic is modulo `2^64`, and lanes are read little-endian.
-/

namespace Zstd.Xxhash64

def prime1 : UInt64 := 0x9E3779B185EBCA87
def prime2 : UInt64 := 0xC2B2AE3D27D4EB4F
def prime3 : UInt64 := 0x165667B19E3779F9
def prime4 : UInt64 := 0x85EBCA77C2B2AE63
def prime5 : UInt64 := 0x27D4EB2F165667C5

/-- Rotate left. Every call site uses a shift in `1..63`. -/
def rotl (x : UInt64) (s : UInt64) : UInt64 :=
  (x <<< s) ||| (x >>> (64 - s))

/-- One accumulator round:

> ```c
> round(accN,laneN):
>   accN = accN + (laneN * PRIME64_2);
>   accN = accN <<< 31;
>   return accN * PRIME64_1;
> ```
-/
def roundAcc (acc lane : UInt64) : UInt64 :=
  rotl (acc + lane * prime2) 31 * prime1

/-- > ```c
> mergeAccumulator(acc,accN):
>   acc  = acc xor round(0, accN);
>   acc  = acc * PRIME64_1;
>   return acc + PRIME64_4;
> ```
-/
def mergeAcc (acc accN : UInt64) : UInt64 :=
  (acc ^^^ roundAcc 0 accN) * prime1 + prime4

/-- Little-endian `UInt64` at byte `i` of `bs` (bytes past the
end read as 0), read by direct indexing: 8 bytes with `UInt64`
wrapping, which is the XXH64 algorithm's own arithmetic. -/
def read64 (bs : ByteArray) (i : Nat) : UInt64 :=
  Id.run do
    let mut value : UInt64 := 0
    for j in [0:8] do
      let index := i + 8 - 1 - j
      value := value * 256 + (bs[index]?.getD 0).toUInt64
    return value

/-- Little-endian `UInt32` at byte `i`, widened to 64 bits. -/
def read32 (bs : ByteArray) (i : Nat) : UInt64 :=
  read64 bs i &&& 0xFFFFFFFF

/-- XXH64 of `input` with the given `seed` (0 for the zstd
content checksum), following the spec's steps in order. -/
def xxh64 (input : ByteArray) (seed : UInt64 := 0) : UInt64 := Id.run do
  let len := input.size
  let mut acc : UInt64 := seed + prime5
  let mut pos := 0
  -- Step 1 and 2: for inputs of at least one stripe (32 bytes),
  -- initialize four accumulators from the seed and process one
  -- stripe per index in `0 .. len / 32`.
  if len >= 32 then
    let mut acc1 : UInt64 := seed + prime1 + prime2
    let mut acc2 : UInt64 := seed + prime2
    let mut acc3 : UInt64 := seed
    let mut acc4 : UInt64 := seed - prime1
    for stripe in [0:(len / 32)] do
      let stripeStart := stripe * 32
      acc1 := roundAcc acc1 (read64 input stripeStart)
      acc2 := roundAcc acc2 (read64 input (stripeStart + 8))
      acc3 := roundAcc acc3 (read64 input (stripeStart + 16))
      acc4 := roundAcc acc4 (read64 input (stripeStart + 24))
    pos := (len / 32) * 32
    -- Step 3: accumulator convergence.
    acc := rotl acc1 1 + rotl acc2 7 + rotl acc3 12 + rotl acc4 18
    acc := mergeAcc acc acc1
    acc := mergeAcc acc acc2
    acc := mergeAcc acc acc3
    acc := mergeAcc acc acc4
  -- Step 4: add the input length.
  acc := acc + UInt64.ofNat len
  -- Step 5: consume the remaining bytes, 8 at a time, then 4, then 1.
  for chunk in [0:((len - pos) / 8)] do
    let chunkStart := pos + chunk * 8
    acc := acc ^^^ roundAcc 0 (read64 input chunkStart)
    acc := rotl acc 27 * prime1 + prime4
  pos := pos + ((len - pos) / 8) * 8
  if pos + 4 <= len then
    acc := acc ^^^ (read32 input pos * prime1)
    acc := rotl acc 23 * prime2 + prime3
    pos := pos + 4
  for byte in (input.extract pos len).data do
    acc := acc ^^^ (UInt64.ofNat byte.toNat * prime5)
    acc := rotl acc 11 * prime1
  -- Step 6: final mix (avalanche).
  acc := (acc ^^^ (acc >>> 33)) * prime2
  acc := (acc ^^^ (acc >>> 29)) * prime3
  acc := acc ^^^ (acc >>> 32)
  return acc

end Zstd.Xxhash64
