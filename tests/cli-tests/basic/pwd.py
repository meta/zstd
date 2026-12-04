#!/usr/bin/env python3
"""Check working-directory consistency for test cases and their hooks."""
import types
import os
from pathlib import Path


here = Path(__file__).resolve()
if Path(os.environ.get("PWD", "")).resolve() != Path.cwd():
    raise RuntimeError("PWD does not name the subprocess working directory")

if "ZSTD_CLI_PWD_HOOK" not in os.environ:
    run_file = here.parent.parent / "run.py"
    runner = types.ModuleType("cli_test_runner")
    runner.__file__ = str(run_file)
    exec(compile(run_file.read_bytes(), str(run_file), "exec"), runner.__dict__)
    hook_dir = Path.cwd() / "hook"
    hook_dir.mkdir()
    options = runner.Options(
        env={"PWD": str(Path.cwd().parent), "ZSTD_CLI_PWD_HOOK": "1"},
        timeout=10,
        verbose=False,
        preserve=True,
        scratch_dir=str(Path.cwd()),
        test_dir=str(here.parent),
        set_exact_output=False,
    )
    suite = runner.TestSuite(str(here.parent), options)
    suite._run_script(str(here), cwd=str(hook_dir))
