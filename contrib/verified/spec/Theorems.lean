/-
# Top-level theorems about the decoder

This module states, in one place, the theorems a reader of the
specification cares about: the monotonicity of the parameterized
decoder in its `DecoderConfig`, and the fact that the
`DecodeError.impossible` error — the marker for "an internal
invariant was violated, so the specification itself has a bug" —
can never be returned by the top-level decode functions.

The reader only needs to check that the statements below say
the right thing; Lean has already checked their proofs. The
proofs themselves live under `Zstd/Proofs/`; they are
implementation details and are not part of the surface a reviewer
needs to read. Only the statements below (and the definitions they
mention) are the contract.
-/

import Zstd.Basic
import Zstd.Dictionary
import Zstd.Decode
import Zstd.Proofs.Monotonicity
import Zstd.Proofs.Impossible

namespace Zstd

/-- Acceptance of an input by the multi-frame decoder: decoding
succeeds and produces exactly `out`. The dictionary is a
`DecodeDictionary`: bytes are resolved at the first frame that
is not skippable, and a parsed dictionary is used as it is
(omitting the dictionary means `.parsed Dictionary.empty`). -/
def Accepts (cfg : DecoderConfig) (dict : DecodeDictionary)
    (input : ByteArray) (out : Array UInt8) : Prop :=
  decodeFrames cfg dict input = .ok out

/-- Rejection of an input by the multi-frame decoder: decoding
stops with some error (which one is not specified). -/
def Rejects (cfg : DecoderConfig) (dict : DecodeDictionary)
    (input : ByteArray) : Prop :=
  ∃ e, decodeFrames cfg dict input = .error e

/-- If the strictest decoder accepts an input, every decoder at
or above it in the permissiveness order (`DecoderConfigLe`) accepts it
with the same output. In particular, all such decoders agree
on valid inputs. -/
theorem strictest_accepts_all (dict : DecodeDictionary)
    (input : ByteArray) (out : Array UInt8) (cfg : DecoderConfig) :
    DecoderConfigLe strictestConfig cfg →
    Accepts strictestConfig dict input out →
    Accepts cfg dict input out :=
  Monotonicity.strictest_accepts_all dict input out cfg

/-- If the loosest decoder rejects an input, every decoder at or
below it in the permissiveness order rejects it. -/
theorem loosest_rejects_all (dict : DecodeDictionary)
    (input : ByteArray) (cfg : DecoderConfig) :
    DecoderConfigLe cfg loosestConfig →
    Rejects loosestConfig dict input →
    Rejects cfg dict input :=
  Monotonicity.loosest_rejects_all dict input cfg

/-- If any decoder rejects an input, the strictest decoder rejects
it too, provided the two are ordered: rejection always matches
the strictest decoder below. -/
theorem rejects_match_strictest (dict : DecodeDictionary)
    (input : ByteArray) (cfg : DecoderConfig) :
    DecoderConfigLe strictestConfig cfg →
    Rejects cfg dict input →
    Rejects strictestConfig dict input :=
  Monotonicity.rejects_match_strictest dict input cfg

/-- The multi-frame decoder never returns `DecodeError.impossible`
for any dictionary input: no input, however malformed, reaches
the internal-invariant checks (checked lookups, loop fallthroughs,
sequence execution) that report a specification bug. A dictionary
that fails to parse stops the decode with its parse error, not
with `.impossible`. -/
theorem decodeFrames_never_impossible (cfg : DecoderConfig)
    (dict : DecodeDictionary)
    (input : ByteArray) :
    decodeFrames cfg dict input ≠ .error .impossible :=
  Proofs.decodeFrames_never_impossible cfg dict input

/-- The whole-input decoder never returns `DecodeError.impossible`
for any dictionary input. -/
theorem decode_never_impossible (cfg : DecoderConfig)
    (dict : DecodeDictionary)
    (input : ByteArray) :
    decode cfg input dict ≠ .error .impossible :=
  Proofs.decode_never_impossible cfg dict input

/-- Any two decoders at or above the strictest that both accept
an input produce the same output. -/
theorem accepting_configs_same_output
    (dict : DecodeDictionary) (input : ByteArray)
    {cfg1 cfg2 : DecoderConfig}
    (h1 : DecoderConfigLe strictestConfig cfg1)
    (h2 : DecoderConfigLe strictestConfig cfg2)
    (out1 out2 : Array UInt8) :
    Accepts cfg1 dict input out1 → Accepts cfg2 dict input out2 →
    out1 = out2 :=
  Monotonicity.accepting_configs_agree dict input h1 h2 out1 out2

/-- When dictionary bytes are valid — they parse under the
configuration — decoding with the bytes and decoding with the
parsed dictionary give exactly the same result: the same
output on success, and the same error on failure. The lazy
timing of the bytes form (no resolution for empty or
skippable-only input) does not matter here, because those
inputs never look at the dictionary in either form. -/
theorem decode_bytes_eq_parsed (cfg : DecoderConfig)
    (bytes : ByteArray) (dict : Dictionary.Dictionary)
    (input : ByteArray) :
    Dictionary.parseDictionary cfg bytes = .ok dict →
    decodeFrames cfg (.bytes bytes) input =
      decodeFrames cfg (.parsed dict) input :=
  fun hparse => Monotonicity.decodeFrames_bytes_eq_parsed hparse input

/-- The strict decoder never returns `DecodeError.impossible`. -/
theorem decodeStrict_never_impossible (input : ByteArray) :
    decodeStrict input ≠ .error .impossible :=
  Proofs.decodeStrict_never_impossible input

end Zstd
