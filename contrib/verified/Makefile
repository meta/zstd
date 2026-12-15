# Verified zstd: Lean specification, proof gate, and differential tests.
#
#   make            build the Lean decoder (spec/.lake/build/bin/ZstdDecoder)
#   make test       build zstd + test tools from this repo, then run the
#                   proof gate, Lean unit tests, and all differential tests
#   make test-proofs / test-unit / test-differential   run one part
#   make clean      remove the Lean build directory (spec/.lake)
#
# Tool overrides (environment or make variables):
#   LAKE, LEAN      Lean toolchain executables (default: lake / lean)
#   ZSTD            zstd CLI passed to the differential tests
#                   (default: ../../programs/zstd, built from this repo)
#   DECODECORPUS    decodecorpus binary (default: ../../tests/decodecorpus)
#   DATAGEN         datagen binary (default: ../../tests/datagen)
#   DECODER         built Lean decoder (default: spec/.lake/build/bin/ZstdDecoder)
#                   If DECODER is set in the environment or on the
#                   command line, that prebuilt binary is used as-is
#                   and the lake executable build is skipped — e.g. a
#                   binary produced by another build system for the
#                   same ZstdDecoder.lean sources.

LAKE ?= lake
LEAN ?= lean

REPO_ROOT := ../..
SPEC_DIR := spec

ZSTD ?= $(REPO_ROOT)/programs/zstd
DECODECORPUS ?= $(REPO_ROOT)/tests/decodecorpus
DATAGEN ?= $(REPO_ROOT)/tests/datagen
DECODER ?= $(CURDIR)/$(SPEC_DIR)/.lake/build/bin/ZstdDecoder

export LAKE LEAN ZSTD DECODECORPUS DATAGEN DECODER

.PHONY: all decoder build-tools test test-proofs test-unit test-differential check clean

all: decoder

decoder:
ifneq ($(filter environment command,$(origin DECODER)),)
	@test -x "$(DECODER)" || { echo "decoder: prebuilt DECODER is not executable: $(DECODER)"; exit 1; }
	@echo "decoder: using prebuilt $(DECODER)"
else
	cd $(SPEC_DIR) && $(LAKE) build ZstdDecoder
	@echo "decoder: $(DECODER)"
endif

# Build the C tools the differential tests compare against, from
# this repository (not a system-installed zstd).
build-tools:
	$(MAKE) -C $(REPO_ROOT)/programs zstd
	$(MAKE) -C $(REPO_ROOT)/tests decodecorpus datagen

test-proofs:
	scripts/check_axioms.sh --project $(SPEC_DIR)

test-unit:
	scripts/run_unit_tests.sh

test-differential: decoder build-tools
	scripts/run_differential_tests.sh

test: decoder build-tools test-proofs test-unit test-differential

check: test

clean:
	rm -rf $(SPEC_DIR)/.lake
