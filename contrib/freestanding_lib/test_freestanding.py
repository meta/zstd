#!/usr/bin/env python3
# ################################################################
# Copyright (c) Meta Platforms, Inc. and affiliates.
# All rights reserved.
#
# This source code is licensed under both the BSD-style license (found in the
# LICENSE file in the root directory of this source tree) and the GPLv2 (found
# in the COPYING file in the root directory of this source tree).
# You may select, at your option, one of the above-listed licenses.
# ##########################################################################

import os
import tempfile
import unittest

from freestanding import PartialPreprocessor


def preprocess_text(text, defs=(), replaces=(), undefs=()):
    pp = PartialPreprocessor(list(defs), list(replaces), list(undefs))
    pp._log = lambda *args, **kwargs: None
    with tempfile.NamedTemporaryFile("w+", delete=False) as f:
        f.write(text)
        path = f.name
    try:
        pp.preprocess(path)
        with open(path, "r") as f:
            return f.read()
    finally:
        os.unlink(path)


class PartialPreprocessorTest(unittest.TestCase):
    def test_true_elif_with_trailing_branches(self):
        src = (
            "#ifndef ZSTD_RESTRICT\n"
            "#  if defined(__STDC_VERSION__) && (__STDC_VERSION__ >= 199901L) && !defined(__cplusplus)\n"
            "#    define ZSTD_RESTRICT restrict\n"
            "#  elif defined(__GNUC__) || defined(__clang__)\n"
            "#    define ZSTD_RESTRICT __restrict__\n"
            "#  elif defined(_MSC_VER)\n"
            "#    define ZSTD_RESTRICT __restrict\n"
            "#  else\n"
            "#    define ZSTD_RESTRICT\n"
            "#  endif\n"
            "#endif\n"
        )
        expected = (
            "#ifndef ZSTD_RESTRICT\n"
            "#  if defined(__STDC_VERSION__) && (__STDC_VERSION__ >= 199901L) && !defined(__cplusplus)\n"
            "#    define ZSTD_RESTRICT restrict\n"
            "#  else\n"
            "#    define ZSTD_RESTRICT __restrict__\n"
            "#  endif\n"
            "#endif\n"
        )
        out = preprocess_text(
            src,
            defs=[("__GNUC__", None)],
            undefs=["__cplusplus", "_MSC_VER"],
        )
        self.assertEqual(out, expected)

    def test_true_elif_directly_before_endif(self):
        src = (
            "#if defined(UNKNOWN_A)\n"
            "int a;\n"
            "#elif defined(ALWAYS_TRUE)\n"
            "int b;\n"
            "#endif\n"
        )
        expected = (
            "#if defined(UNKNOWN_A)\n"
            "int a;\n"
            "#else\n"
            "int b;\n"
            "#endif\n"
        )
        out = preprocess_text(src, defs=[("ALWAYS_TRUE", None)])
        self.assertEqual(out, expected)

    def test_true_elif_with_nested_if(self):
        src = (
            "#if defined(UNKNOWN_A)\n"
            "int a;\n"
            "#elif defined(ALWAYS_TRUE)\n"
            "#  if defined(UNKNOWN_B)\n"
            "int b;\n"
            "#  endif\n"
            "#else\n"
            "int c;\n"
            "#endif\n"
        )
        expected = (
            "#if defined(UNKNOWN_A)\n"
            "int a;\n"
            "#else\n"
            "#  if defined(UNKNOWN_B)\n"
            "int b;\n"
            "#  endif\n"
            "#endif\n"
        )
        out = preprocess_text(src, defs=[("ALWAYS_TRUE", None)])
        self.assertEqual(out, expected)

    def test_false_elif_removed(self):
        src = (
            "#if defined(UNKNOWN_A)\n"
            "int a;\n"
            "#elif defined(ALWAYS_FALSE)\n"
            "int b;\n"
            "#else\n"
            "int c;\n"
            "#endif\n"
        )
        expected = (
            "#if defined(UNKNOWN_A)\n"
            "int a;\n"
            "#else\n"
            "int c;\n"
            "#endif\n"
        )
        out = preprocess_text(src, undefs=["ALWAYS_FALSE"])
        self.assertEqual(out, expected)

    def test_false_if_with_nested_if_in_else(self):
        src = (
            "#if defined(ALWAYS_FALSE)\n"
            "int a;\n"
            "#else\n"
            "#if defined(UNKNOWN_B)\n"
            "int b;\n"
            "#endif\n"
            "int c;\n"
            "#endif\n"
        )
        expected = (
            "#if defined(UNKNOWN_B)\n"
            "int b;\n"
            "#endif\n"
            "int c;\n"
        )
        out = preprocess_text(src, undefs=["ALWAYS_FALSE"])
        self.assertEqual(out, expected)


if __name__ == "__main__":
    unittest.main()
