/-
# Basic types

References below are to RFC 8878 and its errata. (RFC 9659
updates RFC 8878 only for HTTP `zstd` content coding and is
not implemented here.) When RFC 8878 and the upstream format
document differ, the upstream document is normative; those
points cite the relevant `Version changes` entry from
`zstd_compression_format.md` v0.4.8 in addition to an RFC
section.

This module fixes the error type and the decoder configuration
shared by every other module.
-/

namespace Except

/-- Bind reduction lemmas (both hold by definition) for reasoning
about do-notation decoder code. -/
theorem bind_error (e : ε) (f : α → Except ε β) :
    Except.bind (Except.error e) f = Except.error e := rfl

theorem bind_ok (a : α) (f : α → Except ε β) :
    Except.bind (Except.ok a) f = f a := rfl

theorem pure_ok (a : α) : (pure a : Except ε α) = Except.ok a := rfl

end Except

namespace Zstd

/-- The bitstreams decoding is made of, used to say *which*
stream a bit-level error came from: the FSE stream that carries
Huffman weights (and its table description), a Huffman-coded
literals stream, the sequences bitstream (and the sequence
tables' descriptions), or a dictionary's entropy-table
descriptions. -/
inductive StreamKind where
  | fseWeights
  | huffman
  | sequences
  | dictionary
  deriving Repr, DecidableEq, Inhabited

/-- Why decoding stopped: one variant per failure class. Each
variant says where in the format it can arise, citing the most
precise RFC 8878 section for that point. -/
inductive DecodeError where
  /-- The input ended before the byte-oriented structure being
  read was complete. Raised by the byte reader (`Bits.Cursor`)
  and by the top-level loops when a frame or block stream stops
  early. -/
  | truncated
  /-- A bitstream ended before the value being read was complete.
  Raised by the forward and backward bit readers (`Bits`), tagged
  with the stream being read so a rejection says which of the
  block's bitstreams was cut short. -/
  | streamTruncated (stream : StreamKind)
  /-- A backward bitstream is empty or its last byte is `0`, so it
  has no end-mark bit (RFC 8878 §§3.1.1.3.2.1.2, 4.2.2). Raised by
  `Bits.BackwardBits.fromBytes` for FSE and Huffman streams. -/
  | missingEndMark
  /-- The whole input is empty and the configuration is strict
  (RFC 8878 §3.1.1: a frame starts with `Magic_Number`; the
  optimized decoder accepts empty input instead). -/
  | emptyInput
  /-- A frame does not start with `Magic_Number` `0xFD2FB528`
  (RFC 8878 §3.1.1). -/
  | badMagic
  /-- The frame's window is too large for this decoder: either
  its `Window_Descriptor` window log exceeds `maxWindowLog`
  (which applies under every configuration), or its
  `Window_Size` exceeds the configuration's `maxWindowSize`
  limit (which applies only when that limit is `some limit`).
  RFC 8878 §3.1.1.1.2 itself allows at most
  `(1<<41) + 7*(1<<38)` bytes and permits a decoder to reject
  beyond its authorized range. -/
  | windowTooLarge
  /-- A reserved bit is set: the `Reserved_bit` of
  `Frame_Header_Descriptor` (RFC 8878 §3.1.1.1.1.4), or the
  reserved low bits of the sequences `Symbol_Compression_Modes`
  byte (§3.1.1.3.2.1). -/
  | reservedBitSet
  /-- An 8-byte `Frame_Content_Size` holds one of the two reserved
  values `2^64 - 2` or `2^64 - 1`. RFC 8878 §3.1.1.1.4 defines
  the field; rejecting these two values is normative from the
  upstream format document (`zstd_compression_format.md` v0.4.8,
  `Version changes` entry 0.4.8). -/
  | reservedFrameContentSize
  /-- The frame names a `Dictionary_ID` that the supplied
  dictionary does not have (RFC 8878 §§3.1.1.1.3, 5). -/
  | dictionaryIdMismatch
  /-- The stored `Content_Checksum` differs from the low 32 bits
  of the xxHash64 of the decoded content (RFC 8878 §3.1.1;
  the flag is in §3.1.1.1.1.5). -/
  | checksumMismatch
  /-- The decoded size differs from `Frame_Content_Size`
  (RFC 8878 §3.1.1.1.4). -/
  | frameContentSizeMismatch
  /-- A block's `Block_Size` exceeds `Block_Maximum_Size`
  (RFC 8878 §§3.1.1.2.3, 3.1.1.2.4). An RLE block when
  `Block_Maximum_Size` is 0 is a derived case of that bound. -/
  | blockTooLarge
  /-- A compressed block decompresses to more than
  `Block_Maximum_Size` bytes (RFC 8878 §3.1.1.2.4). -/
  | decompressedBlockTooLarge
  /-- `Block_Type` is the `Reserved` value 3
  (RFC 8878 §3.1.1.2.2). -/
  | reservedBlockType
  /-- An FSE table description's `Accuracy_Log` exceeds the
  maximum for the table being read (the caps are in
  RFC 8878 §3.1.1.3.2.1 and §4.2.1.2; §4.1.1 gives the encoding). -/
  | accuracyLogTooLarge
  /-- A symbol in an FSE table description or an RLE sequence
  table exceeds the table's maximum symbol
  (RFC 8878 §§4.1.1, 3.1.1.3.2.1). -/
  | symbolOutOfRange
  /-- An FSE normalized distribution does not describe a complete
  table (frequencies do not build one); `Fse.buildTable` fails
  (RFC 8878 §4.1.1). -/
  | badDistribution
  /-- The 2-interleaved FSE stream for Huffman weights produces
  more symbols than the maximum allowed (255 weights;
  RFC 8878 §4.2.1.2). -/
  | tooManySymbols
  /-- A Huffman `Weight` exceeds `Max_Number_of_Bits + 1` for the
  table's code-length cap (11 in frames per RFC 8878 §4.2.1;
  12 in dictionaries only under `strict = false`), so
  its `Number_of_Bits` would not be positive. Weights arrive as
  nibbles up to 15 (direct representation) or as FSE symbols, so
  this is checked where the weights are known. -/
  | weightTooLarge
  /-- A Huffman weights list is empty (RFC 8878 §4.2.1). -/
  | emptyWeights
  /-- Huffman weights do not complete to a power of two, so no
  full prefix code exists (RFC 8878 §4.2.1). -/
  | badWeightSum
  /-- Fewer than two symbols have a Huffman code
  (RFC 8878 §4.2.1). -/
  | tooFewSymbols
  /-- No symbol has weight 1, so the longest code length cannot
  anchor the code lengths (RFC 8878 §4.2.1). -/
  | noWeightOneSymbol
  /-- A Huffman code length exceeds the maximum (11 bits in
  frames per RFC 8878 §4.2.1; 12 in dictionaries only under
  `strict = false`). -/
  | codeLengthTooLarge
  /-- Huffman code lengths do not form a complete prefix code
  (RFC 8878 §4.2.1.3). -/
  | incompleteCode
  /-- A bitstream has bits left over after decoding, tagged with
  the stream that was not fully consumed
  (RFC 8878 §§3.1.1.3.2.1.2, 4.2.2). -/
  | streamNotConsumed (stream : StreamKind)
  /-- The 4-stream literals jump table points outside the
  streams area (RFC 8878 §3.1.1.3.1.6). -/
  | jumpTableOverrun
  /-- A compressed or treeless literals block declares
  `Compressed_Size` 0, which cannot hold its contents (a tree
  description plus a stream, or a stream alone; derived from
  RFC 8878 §§3.1.1.3.1.5, 4.2.2). -/
  | zeroCompressedSize
  /-- A treeless literals block, or a sequences table in
  `Repeat_Mode`, has no previous table to reuse
  (RFC 8878 §§3.1.1.3.1.1, 3.1.1.3.2.1). -/
  | missingPreviousTable
  /-- The Huffman tree description is larger than the literals
  block that contains it (RFC 8878 §§3.1.1.3.1.5, 4.2.1). -/
  | treeDescriptionOverrun
  /-- A 4-stream literals section declares a `Regenerated_Size`
  below the minimum of 6 bytes for that mode
  (RFC 8878 §3.1.1.3.1.1, as corrected by RFC Errata 7297). A
  decoded size that merely differs from `Regenerated_Size` is
  not this error: the stream lengths fix the decoded size, so a
  mismatch there is `.impossible`. -/
  | regeneratedSizeTooSmall
  /-- A dictionary's stored repeat offsets are 0 or point beyond
  its content (RFC 8878 §5, as tightened by Held RFC Errata 9266). -/
  | badRecentOffsets
  /-- A dictionary handed to `Dictionary.checked` has a table
  that is not well-formed: a Huffman table deeper than 12 bits,
  with other than `2 ^ maxNumBits` entries, a zero-bit entry, or
  a symbol over 255; or a sequences FSE table with an out-of-range
  accuracy log, entry count, bit count, next state, or symbol
  (RFC 8878 §§4.1, 4.2.1, 5; 12 bits is the `strict = false`
  dictionary allowance, not the 11-bit RFC frame cap). Tables
  parsed from bytes are always well-formed, so this only fires
  for dictionaries constructed by hand. -/
  | badDictionaryTable
  /-- `Offset_Value` is 0 (RFC 8878 §§3.1.1.4, 3.1.1.3.2.1.1:
  offset values start at 1). -/
  | offsetValueZero
  /-- `Repeated_Offset1 - 1` underflows for `offset_value = 3`
  with no literals (RFC 8878 §3.1.1.5; Table 18 there is as
  corrected by RFC Errata 6442). -/
  | repeatOffsetUnderflow
  /-- A resolved match offset is 0 (derived from
  RFC 8878 §3.1.1.4). -/
  | offsetZero
  /-- A match offset reaches beyond the addressable history
  (dictionary plus decoded output); offsets into decoded data
  must be no larger than `Window_Size` (RFC 8878 §3.1.1.4 says
  smaller than `Window_Size`; equality is upstream v0.4.8
  entry 0.4.6). -/
  | offsetTooLarge
  /-- A match offset is beyond `Window_Size` but within the
  addressable history, and the configuration's `offsetAllowed`
  policy rejects it. This band is a deliberate divergence from
  RFC 8878 §§3.1.1.4, 5, taken from the optimized decoder's
  behavior. -/
  | offsetBeyondWindow
  /-- A sequence's `literals_length` overruns the decoded
  literals of its block (RFC 8878 §3.1.1.4). -/
  | literalsOverrun
  /-- An internal invariant established earlier in decoding was
  violated. No input, however malformed, should cause this; it
  indicates a bug in this spec rather than in the data. -/
  | impossible
  deriving Repr, DecidableEq, Inhabited

/-- Outcome of a decoding step. -/
abbrev DecodeResult (α : Type) := Except DecodeError α

/-- History immediately before the current prefix, in
chronological order. The two kinds obey different offset bounds:
dictionary content is exempt from the window limit while the
dictionary is active, while round-buffer history (older decoded
output held outside the current segment) obeys the normal window
limit. -/
inductive ExternalHistory where
  /-- Dictionary content preceding the frame's output. -/
  | dictionary (content : ByteArray)
  /-- Older decoded output preceding the current segment, as held
  in a streaming decoder's round buffer. -/
  | window (bytes : ByteArray)
  deriving DecidableEq

instance : Inhabited ExternalHistory := ⟨.window ⟨#[]⟩⟩

/-- The bytes of an external history, whichever kind it is. -/
def ExternalHistory.bytes : ExternalHistory → ByteArray
  | .dictionary content => content
  | .window bytes => bytes

/-- Size of the external history before the prefix, tagged by
kind. This mirrors `ExternalHistory` (which carries the
bytes themselves); `OffsetContext` only needs the size, but keeps
the tag so dictionary and round-buffer history cannot both be
present at once. Dictionary history stays tagged `dictionary`
even past the point where the format drops it (RFC 8878 §5;
upstream v0.4.8 entry 0.4.6): whether matches into a dropped
dictionary are allowed is the `offsetAllowed` policy's
decision, not the tag's. -/
inductive ExternalSize where
  /-- Dictionary content before the prefix. -/
  | dictionary (size : Nat)
  /-- Round-buffer history before the prefix: older decoded
  output held outside the current segment. -/
  | window (size : Nat)
  deriving Repr, DecidableEq

instance : Inhabited ExternalSize := ⟨.window 0⟩

/-- Total external bytes, whichever kind they are. -/
def ExternalSize.size : ExternalSize → Nat
  | .dictionary size => size
  | .window size => size

/-- Dictionary bytes in an external history (0 for round-buffer
history). -/
def ExternalSize.dictSize : ExternalSize → Nat
  | .dictionary size => size
  | .window _ => 0

/-- The size of an external history, tagged by kind: a pure
conversion, with no policy in it. Whether dictionary content
still counts at a given prefix — it is dropped once the prefix
reaches `Window_Size` — is decided where the offset is checked,
in `Execution.checkOffset`. -/
def ExternalHistory.externalSize (history : ExternalHistory) :
    ExternalSize :=
  match history with
  | .dictionary content => .dictionary content.size
  | .window bytes => .window bytes.size

/-- Everything `offsetAllowed` may look at, mirroring the state
the optimized decoder has at the check in `ZSTD_execSequence`
(`lib/decompress/zstd_decompress_block.c`): it compares
`seq.offset` against `oLitEnd - prefixStart` and hard-rejects
beyond `oLitEnd - virtualStart`, so `prefixSize + external.size`
is `oLitEnd - virtualStart`.

`offsetAllowed` is consulted only when the offset is beyond
`windowSize`, is within the total addressable history, and does
not reach into the still-active dictionary. In particular, once
the dictionary would be dropped under the format rules
(`prefixSize >= windowSize`; RFC 8878 §5, as clarified by the
upstream v0.4.8 entry 0.4.6), `offsetAllowed` decides whether
matches into it are nevertheless allowed; the optimized decoder
makes that decision at block/segment granularity (it clips the
external window in `ZSTD_checkContinuity` based on the frame's
decoded size when a segment starts, not at the exact sequence
that crosses the window), which is why `blockStartSize` is
included: a policy can allow dictionary matches for the rest of
a block that started with `blockStartSize < windowSize`, and
reject them in a block that started already out of bounds. -/
structure OffsetContext where
  /-- Repeat-offset-resolved offset of this sequence. -/
  offset : Nat
  /-- `Frame_Header` window size (`ZSTD_DCtx.fParams.windowSize`). -/
  windowSize : Nat
  /-- Bytes decoded in the current segment before this match,
  this sequence's literals included (`oLitEnd - prefixStart`). -/
  prefixSize : Nat
  /-- Bytes decoded in this frame before the current block
  began (`ZSTD_DCtx.decodedSize` at the start of the block, in
  the optimized decoder's terms). The difference
  `prefixSize - blockStartSize` is how far into the current
  block this match is. -/
  blockStartSize : Nat
  /-- External history immediately before the prefix, by kind. -/
  external : ExternalSize
  deriving Repr, DecidableEq, Inhabited

/-- Total addressable history at this sequence. -/
def OffsetContext.totalHistory (c : OffsetContext) : Nat :=
  c.prefixSize + c.external.size

/-- The largest symbol value: every symbol in the format is a
single byte (RFC 8878 §§4.1, 4.2.1). -/
def maxSymbolValue : Nat := 255

/-- The largest window log a `Window_Descriptor` may declare:
a fixed limit of this decoder, not a configuration option.
Every decoder in `lib/`, one-pass and streaming alike, rejects
a descriptor window log above `ZSTD_WINDOWLOG_MAX` while
parsing the frame header (`ZSTD_getFrameHeader_advanced` in
`lib/decompress/zstd_decompress.c`); the value here is that
maximum for a 64-bit build (`ZSTD_WINDOWLOG_MAX` in
`lib/zstd.h`). A single-segment frame has no descriptor and
no window log, so this limit does not apply to it. -/
def maxWindowLog : Nat := 31

/-- The default `Window_Size` limit: none (no cap). See
`DecoderConfig` for the limit's one-pass/streaming semantics. -/
def defaultMaxWindowSize : Option Nat := none

/-- Decoder configuration.

* `strict = true` follows RFC 8878; `strict = false` follows the
  optimized decoder in the two places where it is more lenient than
  RFC 8878 (empty input; 12-bit dictionary Huffman tables).
* `offsetAllowed` decides, per offset, whether an offset beyond
  `Window_Size` but within the addressable history is accepted.
* `maxWindowSize` optionally caps the `Window_Size` a frame may
  declare. `none` (the default) imposes no such cap, matching
  the one-pass decoders in `lib/`, which do not validate this
  limit at all (the fixed `maxWindowLog` limit above still
  applies). `some limit`
  reproduces the streaming decoder's check
  (`ZSTD_decompressStream` in `lib/decompress/zstd_decompress.c`):
  a frame is rejected with `windowTooLarge` when its
  `Window_Size` exceeds `limit`. That check compares the window
  size itself, not the window log, so the mantissa matters, and
  it applies to the resolved window however it was derived: a
  `Window_Descriptor` window (§3.1.1.1.2) and a single-segment
  window (the frame content size, §3.1.1.1.1.2) are treated the
  same. -/
structure DecoderConfig where
  strict : Bool := true
  offsetAllowed : OffsetContext → Bool := fun _ => false
  maxWindowSize : Option Nat := defaultMaxWindowSize

instance : Inhabited DecoderConfig := ⟨{}⟩

/-- The strictest decoder: spec-literal, no offset leniency. -/
def strictestConfig : DecoderConfig where
  strict := true
  offsetAllowed := fun _ => false

/-- The loosest decoder: optimized-literal, all in-history offsets. -/
def loosestConfig : DecoderConfig where
  strict := false
  offsetAllowed := fun _ => true

/-- Permissiveness order on optional window limits: `none` (no
limit) is the most permissive, and `some` limits order by size.
A larger (or absent) limit accepts every window a smaller one
accepts. -/
def WindowSizeLe (a b : Option Nat) : Prop :=
  match b with
  | none => True
  | some limitB =>
    match a with
    | none => False
    | some limitA => limitA ≤ limitB

/-- Permissiveness order on decoder configurations: `a` is at
most as permissive as `b` when `b` is non-strict whenever `a`
is, `b` allows every offset `a` allows, and `b`'s window limit
is at least as permissive as `a`'s (`WindowSizeLe`). Acceptance
is monotone in this order (see `Theorems.lean`). -/
def DecoderConfigLe (a b : DecoderConfig) : Prop :=
  (b.strict = true → a.strict = true) ∧
  (∀ ctx, a.offsetAllowed ctx = true → b.offsetAllowed ctx = true) ∧
  WindowSizeLe a.maxWindowSize b.maxWindowSize

end Zstd

namespace Array

/-- Set an array element, or return `.impossible` if the index is
out of bounds. Call sites are expected to establish that the index
is in bounds; the error marks a violated internal invariant rather
than malformed input. -/
def setOrImpossible {α : Type} (entries : Array α) (index : Nat)
    (entry : α) : Zstd.DecodeResult (Array α) :=
  if h : index < entries.size then
    .ok (entries.set index entry h)
  else
    .error .impossible

end Array
