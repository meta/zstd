/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under both the BSD-style license (found in the
 * LICENSE file in the root directory of this source tree) and the GPLv2 (found
 * in the COPYING file in the root directory of this source tree).
 */
#include "Pzstd.h"
#include "datagen.h"
#include "test/RoundTrip.h"
#include "utils/ScopeGuard.h"
#include "utils/ThreadPool.h"
#include "utils/WorkQueue.h"

#include <algorithm>
#include <cstddef>
#include <cstdio>
#include <gtest/gtest.h>
#include <memory>
#include <random>
#include <string>
#include <vector>

using namespace std;
using namespace pzstd;

TEST(Pzstd, SmallSizes) {
  unsigned seed = std::random_device{}();
  std::fprintf(stderr, "Pzstd.SmallSizes seed: %u\n", seed);
  std::mt19937 gen(seed);

  for (unsigned len = 1; len < 256; ++len) {
    if (len % 16 == 0) {
      std::fprintf(stderr, "%u / 16\n", len / 16);
    }
    std::string inputFile = std::tmpnam(nullptr);
    auto guard = makeScopeGuard([&] { std::remove(inputFile.c_str()); });
    {
      static uint8_t buf[256];
      RDG_genBuffer(buf, len, 0.5, 0.0, gen());
      auto fd = std::fopen(inputFile.c_str(), "wb");
      auto written = std::fwrite(buf, 1, len, fd);
      std::fclose(fd);
      ASSERT_EQ(written, len);
    }
    for (unsigned numThreads = 1; numThreads <= 2; ++numThreads) {
      for (unsigned level = 1; level <= 4; level *= 4) {
        auto errorGuard = makeScopeGuard([&] {
          std::fprintf(stderr, "# threads: %u\n", numThreads);
          std::fprintf(stderr, "compression level: %u\n", level);
        });
        Options options;
        options.overwrite = true;
        options.inputFiles = {inputFile};
        options.numThreads = numThreads;
        options.compressionLevel = level;
        options.verbosity = 1;
        ASSERT_TRUE(roundTrip(options));
        errorGuard.dismiss();
      }
    }
  }
}

TEST(Pzstd, LargeSizes) {
  unsigned seed = std::random_device{}();
  std::fprintf(stderr, "Pzstd.LargeSizes seed: %u\n", seed);
  std::mt19937 gen(seed);

  for (unsigned len = 1 << 20; len <= (1 << 24); len *= 2) {
    std::string inputFile = std::tmpnam(nullptr);
    auto guard = makeScopeGuard([&] { std::remove(inputFile.c_str()); });
    {
      std::unique_ptr<uint8_t[]> buf(new uint8_t[len]);
      RDG_genBuffer(buf.get(), len, 0.5, 0.0, gen());
      auto fd = std::fopen(inputFile.c_str(), "wb");
      auto written = std::fwrite(buf.get(), 1, len, fd);
      std::fclose(fd);
      ASSERT_EQ(written, len);
    }
    for (unsigned numThreads = 1; numThreads <= 16; numThreads *= 4) {
      for (unsigned level = 1; level <= 4; level *= 4) {
        auto errorGuard = makeScopeGuard([&] {
          std::fprintf(stderr, "# threads: %u\n", numThreads);
          std::fprintf(stderr, "compression level: %u\n", level);
        });
        Options options;
        options.overwrite = true;
        options.inputFiles = {inputFile};
        options.numThreads = std::min(numThreads, options.numThreads);
        options.compressionLevel = level;
        options.verbosity = 1;
        ASSERT_TRUE(roundTrip(options));
        errorGuard.dismiss();
      }
    }
  }
}

TEST(Pzstd, DISABLED_ExtremelyLargeSize) {
  unsigned seed = std::random_device{}();
  std::fprintf(stderr, "Pzstd.ExtremelyLargeSize seed: %u\n", seed);
  std::mt19937 gen(seed);

  std::string inputFile = std::tmpnam(nullptr);
  auto guard = makeScopeGuard([&] { std::remove(inputFile.c_str()); });

  {
    // Write 4GB + 64 MB
    constexpr size_t kLength = 1 << 26;
    std::unique_ptr<uint8_t[]> buf(new uint8_t[kLength]);
    auto fd = std::fopen(inputFile.c_str(), "wb");
    auto closeGuard = makeScopeGuard([&] { std::fclose(fd); });
    for (size_t i = 0; i < (1 << 6) + 1; ++i) {
      RDG_genBuffer(buf.get(), kLength, 0.5, 0.0, gen());
      auto written = std::fwrite(buf.get(), 1, kLength, fd);
      if (written != kLength) {
        std::fprintf(stderr, "Failed to write file, skipping test\n");
        return;
      }
    }
  }

  Options options;
  options.overwrite = true;
  options.inputFiles = {inputFile};
  options.compressionLevel = 1;
  if (options.numThreads == 0) {
    options.numThreads = 1;
  }
  ASSERT_TRUE(roundTrip(options));
}

TEST(Pzstd, ExtremelyCompressible) {
  std::string inputFile = std::tmpnam(nullptr);
  auto guard = makeScopeGuard([&] { std::remove(inputFile.c_str()); });
  {
    std::unique_ptr<uint8_t[]> buf(new uint8_t[10000]);
    std::memset(buf.get(), 'a', 10000);
    auto fd = std::fopen(inputFile.c_str(), "wb");
    auto written = std::fwrite(buf.get(), 1, 10000, fd);
    std::fclose(fd);
    ASSERT_EQ(written, 10000);
  }
  Options options;
  options.overwrite = true;
  options.inputFiles = {inputFile};
  options.numThreads = 1;
  options.compressionLevel = 1;
  ASSERT_TRUE(roundTrip(options));
}

namespace {
// Compresses `src` the way pzstd does for stdin with `--stream-size=streamSize`.
// Returns the compressed data, or an empty string upon failure.
std::string compressStream(const std::string& src, size_t streamSize) {
  Options options;
  options.numThreads = 2;
  options.compressionLevel = 1;
  options.verbosity = 0;
  options.streamSrcSize = streamSize;

  auto in = std::tmpfile();
  auto out = std::tmpfile();
  auto guard = makeScopeGuard([&] {
    std::fclose(in);
    std::fclose(out);
  });
  std::fwrite(src.data(), 1, src.size(), in);
  std::rewind(in);

  SharedState state(options);
  WorkQueue<std::shared_ptr<BufferWorkQueue>> outs;
  {
    ThreadPool executor(options.numThreads);
    asyncCompressChunks(state, outs, executor, in, streamSize,
                        options.numThreads, options.determineParameters());
  }
  writeFile(state, outs, out, false);
  if (state.errorHolder.hasError()) {
    state.errorHolder.getError(); // Errors must be read before destruction
    return "";
  }
  std::string compressed(std::ftell(out), '\0');
  std::rewind(out);
  EXPECT_EQ(compressed.size(),
            std::fread(&compressed[0], 1, compressed.size(), out));
  return compressed;
}

// Returns the content size of each zstd frame in `compressed`.
std::vector<unsigned long long> contentSizes(const std::string& compressed) {
  std::vector<unsigned long long> sizes;
  for (size_t pos = 0; pos < compressed.size();) {
    auto frame = compressed.data() + pos;
    auto left = compressed.size() - pos;
    if (!ZSTD_isSkippableFrame(frame, left)) {
      sizes.push_back(ZSTD_getFrameContentSize(frame, left));
    }
    auto frameSize = ZSTD_findFrameCompressedSize(frame, left);
    if (ZSTD_isError(frameSize)) {
      ADD_FAILURE() << ZSTD_getErrorName(frameSize);
      break;
    }
    pos += frameSize;
  }
  return sizes;
}
} // anonymous namespace

TEST(Pzstd, StreamSize) {
  // Level 1 uses 2 MB frames for inputs this large
  constexpr size_t kFrame = 1 << 21;
  std::string src(2 * kFrame + 1000, '\0');
  RDG_genBuffer(&src[0], src.size(), 0.5, 0.0, 0);

  using Sizes = std::vector<unsigned long long>;
  EXPECT_EQ((Sizes{1000}),
            contentSizes(compressStream(src.substr(0, 1000), 1000)));

  auto compressed = compressStream(src, src.size());
  EXPECT_EQ((Sizes{kFrame, kFrame, 1000}), contentSizes(compressed));
  std::string decompressed(src.size(), '\0');
  EXPECT_EQ(src.size(),
            ZSTD_decompress(&decompressed[0], decompressed.size(),
                            compressed.data(), compressed.size()));
  EXPECT_TRUE(src == decompressed);

  // The size isn't written when it is unknown
  EXPECT_EQ((Sizes(3, ZSTD_CONTENTSIZE_UNKNOWN)),
            contentSizes(compressStream(src, 0)));
}

TEST(Pzstd, StreamSizeMismatch) {
  std::string src(5000000, '\0');
  RDG_genBuffer(&src[0], src.size(), 0.5, 0.0, 0);
  for (size_t size : {size_t{1}, size_t{1} << 21, src.size() - 1,
                      src.size() + 1, 2 * src.size()}) {
    EXPECT_TRUE(compressStream(src, size).empty()) << size;
  }
  // Input that ends exactly at the end of a frame
  EXPECT_TRUE(
      compressStream(src.substr(0, 1 << 21), (1 << 21) + 10).empty());
  EXPECT_TRUE(compressStream("", 10).empty());
}
