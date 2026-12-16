Decompressor Permissiveness to Invalid Data
===========================================

This document describes the behavior of the reference decompressor in cases
where it accepts formally invalid data instead of reporting an error.

While the reference decompressor *must* decode any compliant frame following
the specification, its ability to detect erroneous data is on a best effort
basis: the decoder may accept input data that would be formally invalid,
when it causes no risk to the decoder, and which detection would cost too much
complexity or speed regression.

In practice, the vast majority of invalid data are detected, if only because
many corruption events are dangerous for the decoder process (such as
requesting an out-of-bound memory access) and many more are easy to check.

This document lists a few known cases where invalid data was formerly accepted
by the decoder, and what has changed since.


`Block_Size` of an `RLE_Block` larger than `Block_Maximum_Size`
--------------------------------------------------------------

**Last affected version**: v1.6.0

**Produced by the reference compressor**: No

**Example Frame**: `28b5 2ffd 0040 0b00 1061`

The `Block_Size` field of a `Block_Header` is 21 bits wide, and for an `RLE_Block`
it is the size the block regenerates, up to 2,097,151 bytes. It must not exceed
`Block_Maximum_Size`, which is itself capped at 128 KB. The example frame declares
a `Window_Size` of 256 KB, so its `Block_Maximum_Size` is 128 KB, and holds a
single `RLE_Block` that announces 131,073 bytes.

Up to v1.6.0, `Block_Size` was only checked once the block had been regenerated:
`ZSTD_setRleBlock()` wrote that many bytes into the output buffer before the size
was compared to `Block_Maximum_Size`, and reported `dstSize_tooSmall` rather than
a corruption error when the buffer could not hold them. `ZSTD_findFrameCompressedSize()`
and `ZSTD_decompressBound()` accepted the frame.

In newer versions, `Block_Size` is compared to `Block_Maximum_Size` as soon as the
`Block_Header` is read, for all the decompression and frame inspection APIs.


Huffman weights FSE tables naming symbols beyond the maximum weight
--------------------------------------------------------------------

**Last affected version**: v1.6.0

**Produced by the reference compressor**: No

**Example Frames**: `28b5 2ffd 0000 6d00 0042 4002 0610 f0fb 0142 0400 1000` (largest symbol 12) and `28b5 2ffd 0000 6d00 0042 4002 0610 f0fb 5f42 0400 1000` (largest symbol 20)

The symbols of the FSE table that carries Huffman weights are the weights
themselves, so a frame table may only name symbols from 0 to 11, and a
dictionary table may name 12 as well (RFC 8878, sections 4.1.1 and 4.2.1:
a non-zero probability for a symbol outside the valid range is corrupted,
even if that symbol is not used). Both example frames name a larger symbol
while their streams only output weights of 1.

The reference decompressor up to v1.6.0 did not apply this bound to the
table description itself. It only checked the weights that were actually
decoded, so both example frames were accepted and decoded to four zero
bytes, even though their tables name symbols that can never be valid
weights in a frame.

In newer versions, the bound (11 in a frame, 12 in a dictionary) is
applied to the table description itself. A description naming a larger
symbol is corrupted, even if the stream never outputs that symbol.
A dictionary table naming symbol 12 is accepted.


FSE table descriptions that run past their input
------------------------------------------------

**Last affected version**: v1.6.0

**Produced by the reference compressor**: No

**Example Frames**: `28b5 2ffd 0000 2000 0061 6263 6475 0000 0001 9480 4444 4444 4444 4400 152a` and `28b5 2ffd 0000 7d00 0012 c002 0911 3004 3801 27f0 02d6 0300`

An FSE table description (RFC 8878, section 4.1.1) ends when the counts that
it reads bring the remaining probability to 1, so it has no length of its own.
Reading it must not use bits past the end of the input that is available for
it, in a Sequences section or in the FSE stream that carries Huffman weights.

`FSE_readNCount()` reads descriptions through a sliding 4-byte window. When
the window neared the end of the input, it clamped the window to the last
4 bytes and masked the bit position with `& 31`. That discarded any overrun
past the end: the reader re-read the last bytes, the counts it invented from
them could still bring the remaining probability to 1, and the final check
for a bit position past the end could no longer see that it had happened.

The first example frame has a Literals_Length table in its Sequences section
that needs 12 bytes, but only 11 bytes remain in the block from the start of
the table. The reference decompressor up to v1.6.0 accepts it and decodes
`abcdabcdabcdabcdabcdabcdabcd` (28 bytes). The second example frame has a
Huffman tree whose FSE weights stream is 9 bytes, but whose table description
runs past the end of that stream. It decodes to a single byte `03`.

In newer versions, a table description that runs past its input is reported
as a corruption error, in a Sequences section and in FSE-compressed Huffman
weights.


Frame_Content_Size of 2^64-2 or 2^64-1
--------------------------------------

**Last affected version**: v1.6.0

**Produced by the reference compressor**: No

**Example Frames**: `28b5 2ffd c000 ffff ffff ffff ffff 1900 0041 4243` (2^64-1) and `28b5 2ffd c000 feff ffff ffff ffff 1900 0041 4243` (2^64-2)

`Frame_Content_Size` is an 8-byte field in these frames. libzstd uses the two
largest values of that field as sentinels: `ZSTD_CONTENTSIZE_UNKNOWN` (2^64-1)
says that a frame has no `Frame_Content_Size`, and `ZSTD_CONTENTSIZE_ERROR`
(2^64-2) says that the frame could not be read. They cannot be sizes.

The reference decompressor up to v1.6.0 read 2^64-1 as an unknown size. It
decoded the first example frame to `ABC` without checking its size, and
`ZSTD_getFrameContentSize()` returned `ZSTD_CONTENTSIZE_UNKNOWN`. It rejected
2^64-2 when decoding, as the frame does not regenerate that many bytes, but
`ZSTD_getFrameHeader()` and `ZSTD_findFrameCompressedSize()` accepted the frame
while `ZSTD_getFrameContentSize()` reported an error for it. A frame with the
`Single_Segment_flag` was already rejected, as its window size would be too
large.

In newer versions, a frame header with a `Frame_Content_Size` of 2^64-2 or
2^64-1 is a corruption error, for all the decompression and frame inspection
functions.


FSE table descriptions with a single symbol
-------------------------------------------

**Last affected version**: v1.6.0

**Produced by the reference compressor**: No

**Example Frame**: `28b5 2ffd 0000 2000 0061 6263 6445 0000 0001 94f0 0302 0080`

An FSE table description must have two or more symbols with nonzero probability
(RFC 8878, section 4.1.1). The reference compressor encodes a Sequences section
in which every symbol is the same as RLE, and the dictionary builder gives every
symbol a nonzero probability.

The example frame decodes to `abcdddd`. Its Literals_Length table is `f003`:
Accuracy_Log 5, with all 32 probability points assigned to symbol 0.

The reference decompressor up to v1.6.0 accepts such a table in a Sequences
section, and in the entropy tables of a formatted dictionary.
A single-symbol table for FSE-compressed Huffman weights was already rejected,
because such a table consumes no bits, so the weights never finish decoding.

In newer versions, a table description with a single symbol is reported as a
corruption error. A formatted dictionary containing one is rejected when it is
loaded for decompression or compression.


RLE block larger than `Block_Maximum_Size` when `Window_Size` is 0
-------------------------------------------------------------------

**Last affected version**: v1.6.0

**Produced by the reference compressor**: No

**Example Frame**: `28b5 2ffd 2000 0300 0061`

`Block_Maximum_Size` applies to both the decompressed size and the compressed
size of a block. The compressed size of an RLE block is 1 byte, whatever size
it regenerates. A single-segment frame with a `Frame_Content_Size` of 0 has a
`Window_Size` and a `Block_Maximum_Size` of 0, so it can only hold blocks
without content. The example frame has an RLE block that regenerates 0 bytes,
but whose 1 byte of content is larger than `Block_Maximum_Size`.

The one-shot decompressor up to v1.6.0 only compared the regenerated size of
each block to `Block_Maximum_Size`, and accepted this frame. The streaming
decompressor rejected it when it received the input in small pieces, because it
also compared the compressed size.

In newer versions, all decompression APIs compare both sizes.

Huffman-coded streams that are not exactly consumed
---------------------------------------------------

**Last affected version**: v1.6.0

**Produced by the reference compressor**: No

**Example Frame**: `28b5 2ffd 0000 bd01 0006 d40c 8121 0a00 0b00 0b00 ffff ffff ffff ffff ff01 ffff ffff ffff ffff ffff 01ff ffff ffff ffff ffff ff01 ffff ffff ffff ffff ffff 0100`

A Huffman-coded stream must be entirely and exactly consumed: the decoder
reaches the beginning of the stream with all its bits consumed (RFC 8878,
section 4.2.2). The basic decoders check this, but two faster ones
did not:

- The fast decoder of 4 streams (used when each stream is 8 bytes or more, in C
  or in assembly) only checked that each stream produced its number of literals.
  A stream with more bits than needed, or fewer, was accepted, and the decoder
  could read the bits that precede the stream. A last byte of zero, which has no
  end mark, was accepted too. The example frame has a stream with the bits of 72
  literals, from which 80 literals are decoded.
- The decoder of two symbols at a time did not know the length of the first
  symbol of its last table entry, which has the length of two symbols. For the
  last literal of a stream, it set the number of consumed bits to its maximum
  instead of checking it. A stream that was too short or too long for this
  literal was accepted.

The reference decompressor up to v1.6.0 accepts all these streams.

In newer versions, every Huffman decoder requires each stream to be exactly
consumed.


Huffman codes of 12 bits
------------------------

**Last affected version**: v1.6.0

**Produced by the reference compressor**: Yes, up to v1.6.0, only when compressing with a dictionary made by the zstd v0.7 dictionary trainer, which can have a Huffman table with codes of 12 bits

**Example Frame**: `28b5 2ffd 0000 6500 0042 0002 8bcb a987 6543 211f 00`

The maximum code length of a Huffman table is 11 bits (RFC 8878, section 4.2.1:
"This specification limits the maximum code length to 11 bits"). The example
frame has a Huffman table with codes of 1 to 12 bits.

The reference decompressor up to v1.6.0 accepted Huffman tables with codes of
12 bits, and decoded them correctly.

In newer versions, a Huffman table with codes of 12 bits in a frame is a
corruption error.

A dictionary can still have a Huffman table with codes of 12 bits, because the
zstd v0.7 dictionary trainer made them. The decompressor explicitly accepts such
a dictionary, and decodes frames that reuse its table, in any block. The
compressor also accepts such a dictionary, but it does not reuse the table, so
the frames that it makes are valid.


Matches into a formatted dictionary header
------------------------------------------

**Last affected version**: v1.5.7

**Produced by the reference compressor**: Yes, by the multithreaded compressor in v1.3.2 through v1.4.4, when using `ZSTD_CCtx_refPrefix_advanced()` with a formatted dictionary.

**Example Dictionary**: `37a4 30ec 0100 0000 8010 103f 103f 103f 0400 0000 0400 0000 0400 0000 4141 4141 4141 4141 4141 4141 4141 4141`

**Example Frame**: `28b5 2ffd 0300 0100 0000 3d00 0000 0154 0005 012f`

A formatted dictionary contains a header with its magic number, dictionary ID,
entropy tables, and initial repeated offsets. Only the content following this
header is available as match history.

The multithreaded compressor in v1.3.2 through v1.4.4 could treat a formatted
dictionary supplied through `ZSTD_CCtx_refPrefix_advanced()` as raw content,
allowing matches into its header. This bug affected formatted prefixes, not
caller-supplied formatted `ZSTD_CDict` objects or `ZSTD_CCtx_loadDictionary()`.
It was fixed in v1.4.5.

The reference decompressor up to v1.5.7 includes the header in the matchable
history when using a prepared dictionary (`ZSTD_DDict`), including dictionaries
prepared internally by the context and streaming APIs. The example dictionary
has a 28-byte header and 16 bytes of content. The example frame requests a
four-byte match at offset 44, which returns the dictionary magic instead of
reporting corruption. The direct `ZSTD_decompress_usingDict()` API already
rejects this frame.

In newer versions, all decompression APIs exclude the formatted dictionary
header from match history and report a corruption error for such offsets.
Explicitly raw-content dictionaries still expose their entire contents as
match history, even when those bytes start with the dictionary magic.


Truncated Huffman states
------------------------

**Last affected version**: v1.5.6

**Produced by the reference compressor**: No

**Example Frame**: `28b5 2ffd 0000 5500 0072 8001 0420 7e1f 02aa 00`

When using FSE-compressed Huffman weights, the compressed weight bitstream
could contain fewer bits than necessary to decode the initial states.

The reference decompressor up to v1.5.6 will decode truncated or missing
initial states as zero, which can result in a valid Huffman tree if only
the second state is truncated.

In newer versions, truncated initial states are reported as a corruption
error by the decoder.


Offset == 0
-----------

**Last affected version**: v1.5.5

**Produced by the reference compressor**: No

**Example Frame**: `28b5 2ffd 0000 4500 0008 0002 002f 430b ae`

If a sequence is decoded with `literals_length = 0` and `offset_value = 3`
while `Repeated_Offset_1 = 1`, the computed offset will be `0`, which is
invalid.

The reference decompressor up to v1.5.5 processes this case as if the computed
offset was `1`, including inserting `1` into the repeated offset list.
This prevents the output buffer from remaining uninitialized, thus denying a
potential attack vector from an untrusted source.
However, in the rare case where this scenario would be the outcome of a
transmission or storage error, the decoder relies on the checksum to detect
the error.

In newer versions, this case is always detected and reported as a corruption error.


Non-zeroes reserved bits
------------------------

**Last affected version**: v1.5.5

**Produced by the reference compressor**: No

The Sequences section of each block has a header, and one of its elements is a
byte, which describes the compression mode of each symbol.
This byte contains 2 reserved bits which must be set to zero.

The reference decompressor up to v1.5.5 just ignores these 2 bits.
This behavior has no consequence for the rest of the frame decoding process.

In newer versions, the 2 reserved bits are actively checked for value zero,
and the decoder reports a corruption error if they are not.
