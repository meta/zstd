/- Tests for `Zstd.Xxhash64` (XXH64 reference values). Expected values are from the C
reference implementation in `lib/common/xxhash.c` (seed 0),
for inputs of `n` copies of the byte 'a'. Every short size
0-33 is covered, exercising each length class of the
algorithm (<4, 4-8, 9-16, 17-32, and the 32-byte loop),
plus a few longer inputs. Compiling this file runs the
tests: each `example` is checked by kernel evaluation. -/
import Zstd.Xxhash64

set_option maxRecDepth 100000

open Zstd.Xxhash64

private def aBytes (n : Nat) : ByteArray :=
  ⟨Array.replicate n 'a'.toUInt8⟩

example : xxh64 (aBytes 0) = 17241709254077376921 := by decide +kernel
example : xxh64 (aBytes 1) = 15154266338359012955 := by decide +kernel
example : xxh64 (aBytes 2) = 17746056711535830249 := by decide +kernel
example : xxh64 (aBytes 3) = 12538567162312406875 := by decide +kernel
example : xxh64 (aBytes 4) = 4802821936147382066 := by decide +kernel
example : xxh64 (aBytes 5) = 7631154384113844584 := by decide +kernel
example : xxh64 (aBytes 6) = 3798551202285001592 := by decide +kernel
example : xxh64 (aBytes 7) = 15484689607793869541 := by decide +kernel
example : xxh64 (aBytes 8) = 15368021700082495731 := by decide +kernel
example : xxh64 (aBytes 9) = 3236322743703965433 := by decide +kernel
example : xxh64 (aBytes 10) = 3244189723542288463 := by decide +kernel
example : xxh64 (aBytes 11) = 15969950946184239959 := by decide +kernel
example : xxh64 (aBytes 12) = 13256574976586717365 := by decide +kernel
example : xxh64 (aBytes 13) = 10146221970329370565 := by decide +kernel
example : xxh64 (aBytes 14) = 7590497002788707840 := by decide +kernel
example : xxh64 (aBytes 15) = 3875219930408420593 := by decide +kernel
example : xxh64 (aBytes 16) = 15507424804887208297 := by decide +kernel
example : xxh64 (aBytes 17) = 17585476486177455368 := by decide +kernel
example : xxh64 (aBytes 18) = 3137286707079755001 := by decide +kernel
example : xxh64 (aBytes 19) = 12053568585968017140 := by decide +kernel
example : xxh64 (aBytes 20) = 9127029438818004983 := by decide +kernel
example : xxh64 (aBytes 21) = 392126865912265870 := by decide +kernel
example : xxh64 (aBytes 22) = 4146632561583250041 := by decide +kernel
example : xxh64 (aBytes 23) = 9624962449204644069 := by decide +kernel
example : xxh64 (aBytes 24) = 2406403575594775525 := by decide +kernel
example : xxh64 (aBytes 25) = 1272704353491206344 := by decide +kernel
example : xxh64 (aBytes 26) = 1974475144974516604 := by decide +kernel
example : xxh64 (aBytes 27) = 4032288521816454633 := by decide +kernel
example : xxh64 (aBytes 28) = 14855907048291518120 := by decide +kernel
example : xxh64 (aBytes 29) = 17821481058403238719 := by decide +kernel
example : xxh64 (aBytes 30) = 15677231636917270113 := by decide +kernel
example : xxh64 (aBytes 31) = 18322620742291695894 := by decide +kernel
example : xxh64 (aBytes 32) = 9614767607332313815 := by decide +kernel
example : xxh64 (aBytes 33) = 1798061103824220747 := by decide +kernel
example : xxh64 (aBytes 64) = 17067348053093196514 := by decide +kernel
example : xxh64 (aBytes 100) = 3985758137895276467 := by decide +kernel
example : xxh64 (aBytes 128) = 7300379565935374962 := by decide +kernel
example : xxh64 (aBytes 1000) = 6261194739255231011 := by decide +kernel

example : xxh64 "hello".toByteArray = 2794345569481354659 := by decide +kernel
