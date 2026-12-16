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

"""Measure end-to-end throughput of `zstd --adapt` under I/O constraints.

Each run streams the same input into zstd at a limited input rate,
and drains zstd's output at a limited output rate (or into a real file),
then reports average throughput, ratio, and the compression levels chosen over time.

The reference point is the I/O limit : the time the run would take
if compression was never the bottleneck, given the compressed size it achieved.
A good adaptive run stays close to the I/O limit (efficiency near 100%),
while compressing about as well as the strongest fixed level which also keeps up.

--report writes a self-contained HTML page, graphing throughput, compression ratio and level over time.
"""

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time

MiB = 1 << 20
CHUNK = 128 * 1024
SAMPLE_PERIOD = 0.25   # seconds between throughput samples
SIZE_SUFFIXES = {"": 1, "K": 1 << 10, "M": 1 << 20, "G": 1 << 30}
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))


def parse_size(text):
    m = re.fullmatch(r"(\d+)([KMG]?)(?:i?B)?", text.strip(), re.IGNORECASE)
    if not m:
        raise argparse.ArgumentTypeError(f"invalid size: {text}")
    return int(m.group(1)) * SIZE_SUFFIXES[m.group(2).upper()]


class Schedule:
    """Rate limit over time : `RATE` in MiB/s (0 = unlimited),
    or `RATE:SECONDS,RATE:SECONDS,...` : each rate lasts SECONDS, and a rate of 0 pauses.
    The schedule repeats, unless its last rate has no duration : that rate then lasts until the end.
    e.g. `300:2,0:3` : bursts of 2 s at 300 MiB/s, every 5 s ; `200:30,30` : 200 MiB/s, then 30 MiB/s after 30 s"""

    def __init__(self, text):
        self.text = str(text)
        self.segments = []
        try:
            for part in self.text.split(","):
                rate, sep, seconds = part.partition(":")
                self.segments.append((float(rate) * MiB, float(seconds) if sep else None))
        except ValueError:
            raise argparse.ArgumentTypeError(f"invalid rate: {text}")
        self.unlimited = self.segments == [(0.0, None)]
        last_rate, last_duration = self.segments[-1]
        if not self.unlimited and (any(d is None for _, d in self.segments[:-1])
                                   or any(d is not None and d <= 0 for _, d in self.segments)
                                   or not any(r > 0 for r, _ in self.segments) or (last_duration is None and last_rate <= 0)):
            raise argparse.ArgumentTypeError(f"invalid rate schedule: {text}")
        self.period = None if last_duration is None else sum(d for _, d in self.segments)

    def constant(self):
        """@return : the rate in MiB/s if it never changes, else None"""
        return self.segments[0][0] / MiB if len(self.segments) == 1 else None

    def segment_at(self, t):
        """@return : rate and end time of the segment at time t"""
        base = (t // self.period) * self.period if self.period else 0.0
        for rate, duration in self.segments:
            if duration is None:
                return rate, float("inf")
            if t < base + duration:
                return rate, base + duration
            base += duration
        return self.segments[0][0], base + self.segments[0][1]   # t rounded to the end of a period

    def finish(self, t, nbytes):
        """@return : time at which `nbytes`, starting at time `t`, are transferred"""
        while True:
            rate, end = self.segment_at(t)
            if rate > 0:
                if nbytes <= rate * (end - t):
                    return t + nbytes / rate
                nbytes -= rate * (end - t)
            t = end


class Pacer:
    """Limits throughput to a `Schedule`.
    Doesn't accumulate more than `burst` seconds of credit while the other side is stalled,
    like a disk or network link which can't "catch up" after being idle."""

    def __init__(self, schedule, burst=0.1):
        self.schedule = schedule
        self.burst = burst
        self.start = time.monotonic()
        self.t = 0.0

    def take(self, nbytes):
        if self.schedule.unlimited:
            return
        now = time.monotonic() - self.start
        self.t = self.schedule.finish(max(self.t, now - self.burst), nbytes)
        if self.t > now:
            time.sleep(self.t - now)


def build_input(spec, datagen, workdir):
    """Concatenates input sections into a cached file, so every run reads identical data from page cache.
    spec : comma-separated sections, `zeros:SIZE`, `datagen:SIZE[:COMPRESSIBILITY]`, or `file:PATH`"""
    path = os.path.join(workdir, "input-" + hashlib.sha1(spec.encode()).hexdigest()[:12] + ".bin")
    if os.path.exists(path):
        return path
    tmp = path + ".tmp"
    with open(tmp, "wb") as out:
        for seed, section in enumerate(spec.split(",")):
            kind, _, rest = section.partition(":")
            if kind == "zeros":
                remaining = parse_size(rest)
                zeros = bytes(MiB)
                while remaining:
                    n = min(remaining, len(zeros))
                    out.write(zeros[:n])
                    remaining -= n
            elif kind == "datagen":
                size, _, compressibility = rest.partition(":")
                cmd = [datagen, f"-g{parse_size(size)}", f"-s{seed}"]
                if compressibility:
                    cmd.append(f"-P{compressibility}")
                out.flush()
                subprocess.run(cmd, stdout=out, check=True)
            elif kind == "file":
                with open(rest, "rb") as src:
                    while True:
                        buf = src.read(MiB)
                        if not buf:
                            break
                        out.write(buf)
            else:
                sys.exit(f"unknown input section '{section}' (expected zeros:, datagen: or file:)")
    os.replace(tmp, path)
    return path


def stream_digest(f):
    h = hashlib.sha256()
    while True:
        buf = f.read(MiB)
        if not buf:
            return h.hexdigest()
        h.update(buf)


def file_digest(path):
    with open(path, "rb") as f:
        return stream_digest(f)


def decompressed_digest(zstd, path):
    proc = subprocess.Popen([zstd, "-dcq", path], stdout=subprocess.PIPE)
    digest = stream_digest(proc.stdout)
    return digest if proc.wait() == 0 else None


def run_once(zstd, zstd_args, input_path, args, out_path):
    """Runs one compression; returns a dict of measurements."""
    if args.cold_input:
        fd = os.open(input_path, os.O_RDONLY)
        os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
        os.close(fd)
    cmd = [zstd, "-c", "-v", "--progress", f"-T{args.threads}", *zstd_args]
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    start = time.monotonic()
    levels = []        # [time, level], recorded on change
    samples = []       # [time, bytes in, bytes out], every SAMPLE_PERIOD
    counts = {"in": 0, "out": 0}
    errors = []
    done = threading.Event()

    def feed():
        pacer = Pacer(args.in_rate)
        try:
            with open(input_path, "rb") as src:
                while True:
                    buf = src.read(CHUNK)
                    if not buf:
                        break
                    pacer.take(len(buf))
                    proc.stdin.write(buf)
                    counts["in"] += len(buf)
            proc.stdin.close()
        except BrokenPipeError:
            pass
        except Exception as e:  # report instead of hanging the run
            errors.append(e)
            proc.kill()

    def drain():
        pacer = Pacer(args.out_rate)
        fd = proc.stdout.fileno()
        try:
            out = open(out_path, "wb") if out_path else None
            while True:
                buf = os.read(fd, CHUNK)
                if not buf:
                    break
                pacer.take(len(buf))
                counts["out"] += len(buf)
                if out:
                    out.write(buf)
            if out and args.out_file:
                out.flush()
                os.fsync(out.fileno())   # a real output device is only done once data is on it
            if out:
                out.close()
        except Exception as e:  # report instead of hanging the run, e.g. on a full disk
            errors.append(e)
            proc.kill()   # nobody reads zstd's output anymore
        finally:
            done.set()

    def watch_levels():
        pending = b""
        for chunk in iter(lambda: proc.stderr.read1(4096), b""):
            pending += chunk
            *lines, pending = re.split(rb"[\r\n]", pending)
            for line in lines:
                m = re.search(rb"\(L(-?\d+)\)", line)
                if m and (not levels or levels[-1][1] != int(m.group(1))):
                    levels.append([round(time.monotonic() - start, 3), int(m.group(1))])

    def sample():
        while True:
            samples.append([round(time.monotonic() - start, 3), counts["in"], counts["out"]])
            if done.wait(SAMPLE_PERIOD):
                break

    threads = [threading.Thread(target=f) for f in (feed, drain, watch_levels, sample)]
    for t in threads:
        t.start()
    threads[1].join()
    wall = time.monotonic() - start
    proc.wait()
    for t in threads:
        t.join()
    samples.append([round(wall, 3), counts["in"], counts["out"]])
    if errors:
        raise errors[0]
    if proc.returncode != 0:
        sys.exit(f"{' '.join(cmd)} failed with exit code {proc.returncode}")
    return {"wall": wall, "in": counts["in"], "out": counts["out"], "levels": levels, "samples": samples}


def io_limit(run, scenario):
    """Time the run would take if only limited by input and output rates."""
    in_rate, out_rate = Schedule(scenario["in_rate"]), Schedule(scenario["out_rate"])
    t_in = in_rate.finish(0, run["in"]) if not in_rate.unlimited else 0
    t_out = out_rate.finish(0, run["out"]) if not out_rate.unlimited else 0
    return max(t_in, t_out)


def describe_rate(text):
    return "unlimited" if Schedule(text).unlimited else f"{text} MiB/s"


def describe_levels(levels, wall):
    if not levels:
        return "-", "-"
    weighted = 0.0
    for (t, lvl), nxt in zip(levels, levels[1:] + [[wall, None]]):
        weighted += lvl * (min(nxt[0], wall) - min(t, wall))
    span = wall - min(levels[0][0], wall)
    mean = weighted / span if span > 0 else levels[-1][1]
    lo, hi = min(l for _, l in levels), max(l for _, l in levels)
    return f"{lo}..{hi}", f"{mean:.1f}"


def summarize(run, scenario):
    """Adds derived statistics to a run."""
    limit = io_limit(run, scenario)
    span, mean = describe_levels(run["levels"], run["wall"])
    run.update(throughput=run["in"] / MiB / run["wall"], ratio=run["in"] / max(run["out"], 1),
               io_limit=limit, efficiency=limit / run["wall"] if limit > 0 else None,
               level_span=span, level_mean=mean)
    return run


def print_header():
    header = (f"{'binary':<12} {'args':<18} {'wall':>8} {'avg MiB/s':>10} {'I/O limit':>9} {'effic.':>7}"
              f" {'ratio':>7} {'levels':>9} {'mean':>5}")
    print(header)
    print("-" * len(header))


def print_run(run):
    efficiency = f"{run['efficiency'] * 100:.0f}%" if run["efficiency"] is not None else "-"
    print(f"{run['name']:<12} {run['label']:<18} {run['wall']:>7.1f}s {run['throughput']:>10.1f} {run['io_limit']:>8.1f}s "
          f"{efficiency:>7} {run['ratio']:>7.3f} {run['level_span']:>9} {run['level_mean']:>5}{run.get('status', '')}",
          flush=True)


def describe_scenario(s):
    return (f"input: {s['data']} ({s['input_size'] / MiB:.0f} MiB), "
            f"in-rate: {describe_rate(s['in_rate'])}, out-rate: {describe_rate(s['out_rate'])}"
            f"{', out-file: ' + s['out_file'] if s.get('out_file') else ''}, threads: {s['threads']}")


def write_report(path, all_results, window):
    scenarios = [{"title": r["scenario"].get("title") or r["scenario"]["data"],
                  "description": describe_scenario(r["scenario"]),
                  "inRate": Schedule(r["scenario"]["in_rate"]).constant() or 0, "runs": r["runs"]} for r in all_results]
    data = json.dumps({"window": window, "scenarios": scenarios})
    with open(path, "w") as f:
        f.write(REPORT_TEMPLATE.replace("__DATA__", data.replace("</", "<\\/")))


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="examples:\n"
               "  # issue #2200 : low entropy data first, then harder data, input limited to 50 MiB/s\n"
               "  %(prog)s --data zeros:512M,datagen:1G --in-rate 50 --levels 6,12 --report adapt.html\n"
               "  # slow output device : compare a new build against a reference build\n"
               "  %(prog)s --zstd new=../programs/zstd --zstd old=/path/to/zstd --in-rate 0 --out-rate 30\n"
               "  # bursty input : 2 s at 300 MiB/s, then 3 s without input, repeated\n"
               "  %(prog)s --data datagen:2G --in-rate 300:2,0:3\n"
               "  # real system : real input file, written to a real (slow) disk\n"
               "  %(prog)s --data file:backup.tar --in-rate 0 --out-file /mnt/hdd/adapt_bench.zst\n")
    parser.add_argument("--zstd", action="append", metavar="[NAME=]PATH",
                        help="zstd binary to test, can be repeated (default: ../programs/zstd)")
    parser.add_argument("--data", default="zeros:256M,datagen:768M",
                        help="input sections: zeros:SIZE, datagen:SIZE[:COMPRESSIBILITY%%], file:PATH (default: %(default)s)")
    parser.add_argument("--in-rate", type=Schedule, default=Schedule(50),
                        help="input rate limit in MiB/s, 0 = unlimited, or a schedule RATE:SECONDS,... (see Schedule) (default: 50)")
    parser.add_argument("--out-rate", type=Schedule, default=Schedule(0),
                        help="output rate limit in MiB/s, 0 = unlimited, or a schedule RATE:SECONDS,... (default: 0)")
    parser.add_argument("--out-file", help="write compressed output to this file (fsync'ed, included in timing) instead of discarding it")
    parser.add_argument("-T", "--threads", type=int, default=4, help="zstd worker threads (default: %(default)s)")
    parser.add_argument("--adapt", default="--adapt", help="adaptive mode arguments, empty to skip (default: %(default)s)")
    parser.add_argument("--start-level", type=int, default=3, help="initial level of adaptive runs (default: %(default)s)")
    parser.add_argument("--levels", default="",
                        help="comma-separated fixed levels to run as references with the first binary, e.g. 3,9,19")
    parser.add_argument("--repeat", type=int, default=1,
                        help="run each binary in adaptive mode N times, alternating binaries, and summarize with the median (default: %(default)s)")
    parser.add_argument("--verify", action="store_true", help="decompress each result and compare it with the input")
    parser.add_argument("--trace", action="store_true", help="print the levels chosen over time by adaptive runs")
    parser.add_argument("--report", metavar="FILE.html", help="write an HTML report graphing throughput, compression ratio and level over time")
    parser.add_argument("--window", type=float,
                        help="moving average window of throughput graphs, in seconds (default: longest run / 30, at least 2)")
    parser.add_argument("--title", help="scenario title, in reports (default: --data)")
    parser.add_argument("--save", metavar="FILE.json", help="save raw results, to re-render them later with --load")
    parser.add_argument("--load", metavar="FILE.json", nargs="+",
                        help="don't run anything : load results saved with --save, several files are combined in one report")
    parser.add_argument("--datagen", default=os.path.join(SCRIPT_DIR, "datagen"), help="datagen binary (default: %(default)s)")
    parser.add_argument("--workdir", default=os.path.join(tempfile.gettempdir(), "zstd_adapt_bench"),
                        help="where to cache generated input (default: %(default)s)")
    parser.add_argument("--cold-input", action="store_true",
                        help="drop the input from the page cache before each run (Linux), so that it's read from the device of --workdir")
    args = parser.parse_args()

    if args.load:
        all_results = []
        for path in args.load:
            with open(path) as f:
                results = json.load(f)
            print(describe_scenario(results["scenario"]))
            print_header()
            for run in results["runs"]:
                print_run(summarize(run, results["scenario"]))
            print_medians(results["runs"])
            print()
            all_results.append(results)
    else:
        all_results = [run_all(args)]
    if args.trace:
        for results in all_results:
            for run in results["runs"]:
                if run["adaptive"]:
                    print(f"\n{run['name']} levels: " + " -> ".join(f"L{lvl}@{t:.1f}s" for t, lvl in run["levels"]))
    if args.save:
        if len(all_results) > 1:
            sys.exit("--save takes a single scenario")
        with open(args.save, "w") as f:
            json.dump(all_results[0], f)
    if args.report:
        write_report(args.report, all_results, args.window)
        print(f"\nreport: {os.path.abspath(args.report)}")


def run_all(args):
    binaries = []
    for spec in args.zstd or [os.path.join(SCRIPT_DIR, "..", "programs", "zstd")]:
        name, sep, path = spec.partition("=")
        binaries.append((name, path) if sep else (os.path.basename(spec), spec))
    adapt_args = [f"-{args.start_level}", *args.adapt.split()] if args.adapt else None
    runs = []
    for repetition in range(args.repeat):
        # alternate binaries order, so that slow drifts of the system don't favor one of them
        order = binaries if repetition % 2 == 0 else binaries[::-1]
        runs += [(name, zstd, adapt_args, repetition) for name, zstd in order if adapt_args]
    runs += [(binaries[0][0], binaries[0][1], [f"-{lvl}"], 0) for lvl in filter(None, args.levels.split(","))]

    if "datagen:" in args.data and not os.access(args.datagen, os.X_OK):
        sys.exit(f"{args.datagen} not found : build it with `make -C {SCRIPT_DIR} datagen`")
    if args.verify and args.out_file:
        sys.exit("--verify can't be combined with --out-file : verify the output file manually")
    os.makedirs(args.workdir, exist_ok=True)
    input_path = build_input(args.data, args.datagen, args.workdir)
    input_digest = file_digest(input_path) if args.verify else None
    verify_path = os.path.join(args.workdir, "output.zst")

    scenario = {"data": args.data, "input_size": os.path.getsize(input_path), "in_rate": args.in_rate.text,
                "out_rate": args.out_rate.text, "out_file": args.out_file, "threads": args.threads, "title": args.title}
    print(describe_scenario(scenario))
    print_header()
    results = {"scenario": scenario, "runs": []}
    for name, zstd, zargs, repetition in runs:
        out_path = args.out_file or (verify_path if args.verify else None)
        run = run_once(zstd, zargs, input_path, args, out_path)
        run.update(name=name, label=" ".join(zargs), adaptive=zargs is adapt_args, repetition=repetition)
        if args.verify:
            run["status"] = " verified" if decompressed_digest(zstd, verify_path) == input_digest else " CORRUPTED"
        results["runs"].append(summarize(run, scenario))
        print_run(run)
    print_medians(results["runs"])
    return results


def median_runs(runs):
    """Groups repetitions of the same binary and arguments;
    returns, for each group, its median run (by average throughput) and its throughput range."""
    groups = {}
    for run in runs:
        groups.setdefault((run["name"], run["label"]), []).append(run)
    medians = []
    for group in groups.values():
        ranked = sorted(group, key=lambda r: r["throughput"])
        medians.append((ranked[(len(ranked) - 1) // 2], ranked[0]["throughput"], ranked[-1]["throughput"], len(ranked)))
    return medians


def print_medians(runs):
    medians = median_runs(runs)
    if all(n == 1 for *_, n in medians):
        return
    print("\nmedian average throughput, and ratio of the median run :")
    for run, lo, hi, n in medians:
        print(f"  {run['name']:<12} {run['label']:<18} {run['throughput']:>7.1f} MiB/s  (range {lo:.1f} - {hi:.1f}, {n} runs)"
              f"  ratio {run['ratio']:.3f}")


REPORT_TEMPLATE = r"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>zstd --adapt throughput</title>
<style>
.viz-root {
  color-scheme: light;
  --surface-1: #fcfcfb; --page: #f9f9f7;
  --text-primary: #0b0b0b; --text-secondary: #52514e; --text-muted: #898781;
  --grid: #e1e0d9; --axis: #c3c2b7; --border: rgba(11,11,11,0.10); --delta-good: #006300; --delta-bad: #d03b3b;
  --series-1: #2a78d6; --series-2: #eb6834; --series-3: #1baf7a; --series-4: #eda100;
  --series-5: #e87ba4; --series-6: #008300; --series-7: #6250d6; --series-8: #e34948;
}
@media (prefers-color-scheme: dark) {
  :root:where(:not([data-theme="light"])) .viz-root {
    color-scheme: dark;
    --surface-1: #1a1a19; --page: #0d0d0d;
    --text-primary: #f0efec; --text-secondary: #c3c2b7; --text-muted: #898781;
    --grid: #2c2c2a; --axis: #383835; --border: rgba(255,255,255,0.10); --delta-good: #0ca30c; --delta-bad: #e66767;
    --series-1: #3987e5; --series-2: #d95926; --series-3: #199e70; --series-4: #c98500;
    --series-5: #d55181; --series-6: #008300; --series-7: #9085e9; --series-8: #e66767;
  }
}
:root[data-theme="dark"] .viz-root {
  color-scheme: dark;
  --surface-1: #1a1a19; --page: #0d0d0d;
  --text-primary: #f0efec; --text-secondary: #c3c2b7; --text-muted: #898781;
  --grid: #2c2c2a; --axis: #383835; --border: rgba(255,255,255,0.10); --delta-good: #0ca30c; --delta-bad: #e66767;
  --series-1: #3987e5; --series-2: #d95926; --series-3: #199e70; --series-4: #c98500;
  --series-5: #d55181; --series-6: #008300; --series-7: #9085e9; --series-8: #e66767;
}
body { margin: 0; background: var(--page, #f9f9f7); }
.viz-root { font-family: system-ui, -apple-system, "Segoe UI", sans-serif; color: var(--text-primary);
  background: var(--page); padding: 24px; max-width: 960px; margin: 0 auto; }
h1 { font-size: 20px; font-weight: 600; margin: 0 0 4px; }
.sub { color: var(--text-secondary); font-size: 13px; margin: 0 0 20px; }
.tiles { display: flex; flex-wrap: wrap; gap: 12px; margin-bottom: 20px; }
.tile { background: var(--surface-1); border: 1px solid var(--border); border-radius: 8px; padding: 12px 16px; min-width: 150px; }
.tile .label { display: flex; align-items: center; gap: 6px; color: var(--text-secondary); font-size: 12px; }
.tile .value { font-size: 26px; font-weight: 600; margin-top: 4px; }
.tile .value small { font-size: 13px; font-weight: 400; color: var(--text-secondary); }
.tile .delta { font-size: 12px; margin-top: 2px; }
.key { display: inline-block; width: 14px; height: 2px; border-radius: 1px; }
.swatch { display: inline-block; width: 10px; height: 10px; border-radius: 2px; }
.card { background: var(--surface-1); border: 1px solid var(--border); border-radius: 8px; padding: 16px; margin-bottom: 16px; position: relative; }
.card h2 { font-size: 14px; font-weight: 600; margin: 0 0 2px; }
.card .note { color: var(--text-secondary); font-size: 12px; margin: 0 0 8px; }
.legend { display: flex; flex-wrap: wrap; gap: 16px; font-size: 12px; color: var(--text-secondary); margin-bottom: 4px; }
.legend span { display: inline-flex; align-items: center; gap: 6px; }
svg { display: block; width: 100%; height: auto; overflow: visible; }
svg text { font-size: 11px; fill: var(--text-muted); font-variant-numeric: tabular-nums; }
svg .endlabel { fill: var(--text-secondary); }
.scenario-title { font-size: 17px; font-weight: 600; margin: 36px 0 4px; }
.tooltip { position: absolute; pointer-events: none; background: var(--surface-1); border: 1px solid var(--border);
  border-radius: 6px; padding: 8px 10px; font-size: 12px; box-shadow: 0 2px 8px rgba(0,0,0,0.12); display: none; min-width: 170px; }
.tooltip .t { color: var(--text-muted); margin-bottom: 4px; }
.tooltip .row { display: flex; align-items: center; gap: 6px; line-height: 1.6; }
.tooltip .row b { font-weight: 600; min-width: 64px; }
.tooltip .row span:last-child { color: var(--text-secondary); }
table { width: 100%; border-collapse: collapse; font-size: 12px; font-variant-numeric: tabular-nums; }
th, td { text-align: right; padding: 6px 8px; border-bottom: 1px solid var(--grid); }
th { color: var(--text-secondary); font-weight: 600; }
th:first-child, td:first-child, th:nth-child(2), td:nth-child(2) { text-align: left; }
</style>
</head>
<body>
<div class="viz-root">
  <h1>zstd --adapt throughput</h1>
  <div id="overview"></div>
  <div id="scenarios"></div>
</div>
<script>
const DATA = __DATA__;
const SVGNS = "http://www.w3.org/2000/svg";
const el = (tag, attrs = {}, parent) => {
  const e = document.createElementNS(SVGNS, tag);
  for (const [k, v] of Object.entries(attrs)) e.setAttribute(k, v);
  if (parent) parent.appendChild(e);
  return e;
};
const html = (tag, cls, text, parent) => {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined) e.textContent = text;
  if (parent) parent.appendChild(e);
  return e;
};
const fmt = (v, d = 1) => v.toLocaleString(undefined, {minimumFractionDigits: d, maximumFractionDigits: d});
const keyed = (parent, color, text, cls = "key") => {
  const k = html("span", cls, undefined, parent); k.style.background = color;
  if (text !== undefined) parent.appendChild(document.createTextNode(text));
};
// repetitions of the same binary and arguments form one group, drawn from its median run (by average throughput).
// colors follow groups in a fixed order : adaptive runs of each binary, then fixed level references.
function group(runs) {
  const groups = [];
  for (const r of runs) {
    const title = r.adaptive ? `${r.name} --adapt` : `${r.name} ${r.label}`;
    let g = groups.find(x => x.title === title);
    if (!g) groups.push(g = {title, name: r.name, label: r.label, adaptive: r.adaptive, runs: []});
    g.runs.push(r);
  }
  return groups.map((g, i) => {
    const ranked = [...g.runs].sort((a, b) => a.throughput - b.throughput);
    const median = ranked[(ranked.length - 1) >> 1];
    const ratios = g.runs.map(r => r.ratio);
    return {...median, ...g, color: `var(--series-${(i % 8) + 1})`, n: ranked.length,
            lo: ranked[0].throughput, hi: ranked[ranked.length - 1].throughput,
            ratioLo: Math.min(...ratios), ratioHi: Math.max(...ratios)};
  });
}
const scenarios = DATA.scenarios.map(s => ({...s, groups: group(s.runs),
  window: DATA.window || Math.max(2, Math.max(...s.runs.map(r => r.wall)) / 30)}));
const rangeText = g => g.n > 1 ? `median of ${g.n}, range ${fmt(g.lo)}–${fmt(g.hi)}` : "";

// moving average throughput, from cumulative input samples
function throughput(r, window) {
  const s = r.samples, out = [];
  let j = 0;
  for (let i = 0; i < s.length; i++) {
    while (s[i][0] - s[j][0] > window) j++;
    const lo = j > 0 ? j - 1 : 0;
    const dt = s[i][0] - s[lo][0];
    out.push([s[i][0], dt > 0 ? (s[i][1] - s[lo][1]) / dt / 1048576 : 0]);
  }
  return out;
}
// cumulative input, in MiB
const processed = r => r.samples.map(([t, i]) => [t, i / 1048576]);
// level as a step function, extended to the end of the run
function levelSteps(r) {
  const pts = r.levels.map(([t, l]) => [t, l]);
  if (pts.length) pts.push([r.wall, pts[pts.length - 1][1]]);
  return pts;
}
const valueAt = (pts, t, step) => {
  if (!pts.length || t < pts[0][0] || t > pts[pts.length - 1][0]) return null;
  let lo = 0, hi = pts.length - 1;
  while (hi - lo > 1) { const m = (lo + hi) >> 1; if (pts[m][0] <= t) lo = m; else hi = m; }
  return step ? pts[lo][1] : (t - pts[lo][0] < pts[hi][0] - t ? pts[lo][1] : pts[hi][1]);
};
function niceTicks(max, n) {
  const raw = max / n, mag = Math.pow(10, Math.floor(Math.log10(raw)));
  const step = [1, 2, 2.5, 5, 10].map(m => m * mag).find(s => s >= raw);
  const ticks = [];
  for (let v = 0; v <= max + 1e-9; v += step) ticks.push(v);
  return ticks;
}
function hideTip(tip, cross) { tip.style.display = "none"; if (cross) cross.setAttribute("visibility", "hidden"); }
function placeTip(tip, svg, px) {
  tip.style.display = "block";
  const box = svg.getBoundingClientRect();
  tip.style.left = `${px + 12 + tip.offsetWidth > svg.offsetLeft + box.width ? px - tip.offsetWidth - 12 : px + 12}px`;
  tip.style.top = `${svg.offsetTop + 8}px`;
}

function lineChart(card, series, opts) {
  const svg = el("svg", {}, card), tip = html("div", "tooltip", undefined, card);
  const W = 900, H = opts.height, M = {l: 44, r: 170, t: 8, b: 28};
  svg.setAttribute("viewBox", `0 0 ${W} ${H}`);
  const tMax = Math.max(...series.map(s => s.pts.length ? s.pts[s.pts.length - 1][0] : 0), 1);
  const yMin = opts.yMin(series), yMax = opts.yMax(series);
  const x = t => M.l + t / tMax * (W - M.l - M.r);
  const y = v => H - M.b - (v - yMin) / (yMax - yMin || 1) * (H - M.t - M.b);
  for (const v of opts.yTicks(yMin, yMax)) {
    el("line", {x1: M.l, x2: W - M.r, y1: y(v), y2: y(v), stroke: v === yMin ? "var(--axis)" : "var(--grid)", "stroke-width": 1}, svg);
    el("text", {x: M.l - 6, y: y(v) + 4, "text-anchor": "end"}, svg).textContent = opts.yFormat(v);
  }
  const tTicks = niceTicks(tMax, 8), tDigits = tTicks.length > 1 && tTicks[1] < 1 ? 1 : 0;
  for (const t of tTicks)
    el("text", {x: x(t), y: H - M.b + 16, "text-anchor": "middle"}, svg).textContent = `${fmt(t, tDigits)} s`;
  if (opts.clipNote) el("text", {x: W - M.r, y: M.t + 10, "text-anchor": "end"}, svg).textContent = opts.clipNote;
  if (opts.refLine) {
    const ry = y(opts.refLine.value);
    el("line", {x1: M.l, x2: W - M.r, y1: ry, y2: ry, stroke: "var(--text-muted)", "stroke-width": 1}, svg);
    el("text", {x: M.l + 4, y: ry - 5}, svg).textContent = opts.refLine.label;
  }
  const clipId = `clip${lineChart.count = (lineChart.count || 0) + 1}`;
  el("rect", {x: M.l, y: M.t - 4, width: W - M.l - M.r + 8, height: H - M.t - M.b + 8}, el("clipPath", {id: clipId}, el("defs", {}, svg)));
  const plot = el("g", {"clip-path": `url(#${clipId})`}, svg);
  const ends = [];
  for (const s of series) {
    if (!s.pts.length) continue;
    let d = "";
    s.pts.forEach(([t, v], i) => {
      if (i === 0) d += `M${x(t)},${y(v)}`;
      else d += opts.step ? `H${x(t)}V${y(v)}` : `L${x(t)},${y(v)}`;
    });
    el("path", {d, fill: "none", stroke: s.color, "stroke-width": 2, "stroke-linejoin": "round", "stroke-linecap": "round"}, plot);
    const [lt, lv] = s.pts[s.pts.length - 1];
    const ly = Math.max(M.t, Math.min(y(lv), H - M.b));
    el("circle", {cx: x(lt), cy: ly, r: 4, fill: s.color, stroke: "var(--surface-1)", "stroke-width": 2}, svg);
    ends.push({s, x: x(lt), y: ly});
  }
  // direct end labels in the right margin, with leader lines to each line end
  ends.sort((a, b) => a.y - b.y);
  let lastY = -Infinity;
  const lx = W - M.r + 14;
  for (const e of ends) {
    const ly = Math.max(e.y, lastY + 14);
    lastY = ly;
    el("line", {x1: e.x + 6, y1: e.y, x2: lx - 3, y2: ly, stroke: "var(--axis)", "stroke-width": 1}, svg);
    el("text", {x: lx, y: ly + 4, class: "endlabel"}, svg).textContent = opts.endLabel(e.s);
  }
  // hover : crosshair snapping to the nearest sample, one readout for every series
  const cross = el("line", {y1: M.t, y2: H - M.b, stroke: "var(--axis)", "stroke-width": 1, visibility: "hidden"}, svg);
  const hit = el("rect", {x: M.l, y: 0, width: W - M.l - M.r, height: H, fill: "transparent", tabindex: 0}, svg);
  const show = clientX => {
    const box = svg.getBoundingClientRect(), scale = W / box.width;
    const t = Math.max(0, Math.min(tMax, ((clientX - box.left) * scale - M.l) / (W - M.l - M.r) * tMax));
    cross.setAttribute("x1", x(t)); cross.setAttribute("x2", x(t)); cross.setAttribute("visibility", "visible");
    tip.replaceChildren();
    html("div", "t", `t = ${fmt(t, 1)} s`, tip);
    for (const s of series) {
      const v = valueAt(s.pts, t, opts.step);
      const row = html("div", "row", undefined, tip);
      keyed(row, s.color);
      html("b", null, v === null ? "done" : opts.tipFormat(v), row);
      html("span", null, s.title, row);
    }
    placeTip(tip, svg, x(t) / scale + svg.offsetLeft);
  };
  hit.addEventListener("pointermove", e => show(e.clientX));
  hit.addEventListener("pointerleave", () => hideTip(tip, cross));
  hit.addEventListener("focus", () => { const b = svg.getBoundingClientRect(); show(b.left + b.width / 2); });
  hit.addEventListener("blur", () => hideTip(tip, cross));
}

function legend(card, series, cls = "key") {
  const box = html("div", "legend", undefined, card);
  for (const s of series) keyed(html("span", null, undefined, box), s.color, s.title, cls);
}

// overview : average throughput of adaptive runs, one group of columns per scenario
function overview(container, metric) {
  const adaptive = scenarios.map(s => s.groups.filter(r => r.adaptive));
  const names = [...new Set(adaptive.flat().map(r => r.name))];
  if (!names.length) return;
  const card = html("div", "card", undefined, container);
  html("h2", null, metric.title, card);
  html("p", "note", metric.note, card);
  legend(card, names.map(n => adaptive.flat().find(r => r.name === n)), "swatch");
  const svg = el("svg", {}, card), tip = html("div", "tooltip", undefined, card);
  const W = 900, H = 260, M = {l: 44, r: 10, t: 24, b: 44}, BAR = 24, GAP = 2;
  svg.setAttribute("viewBox", `0 0 ${W} ${H}`);
  const yMax = Math.max(...adaptive.flat().map(r => metric.hi(r))) * 1.12;
  const y = v => H - M.b - v / yMax * (H - M.t - M.b);
  for (const v of niceTicks(yMax, 4)) {
    el("line", {x1: M.l, x2: W - M.r, y1: y(v), y2: y(v), stroke: v === 0 ? "var(--axis)" : "var(--grid)", "stroke-width": 1}, svg);
    el("text", {x: M.l - 6, y: y(v) + 4, "text-anchor": "end"}, svg).textContent = fmt(v, metric.digits);
  }
  const band = (W - M.l - M.r) / scenarios.length;
  scenarios.forEach((s, si) => {
    const runs = adaptive[si], groupW = runs.length * BAR + (runs.length - 1) * GAP;
    const x0 = M.l + si * band + (band - groupW) / 2;
    runs.forEach((r, ri) => {
      const bx = x0 + ri * (BAR + GAP), by = y(metric.value(r)), bh = y(0) - by, rad = Math.min(4, bh);
      // 4px rounded data end, square at the baseline
      el("path", {d: `M${bx},${y(0)}V${by + rad}Q${bx},${by} ${bx + rad},${by}H${bx + BAR - rad}Q${bx + BAR},${by} ${bx + BAR},${by + rad}V${y(0)}Z`,
                  fill: r.color}, svg);
      if (r.n > 1) el("line", {x1: bx + BAR / 2, x2: bx + BAR / 2, y1: y(metric.lo(r)), y2: y(metric.hi(r)), stroke: "var(--text-secondary)", "stroke-width": 1}, svg);
      el("text", {x: bx + BAR / 2, y: Math.min(by, y(metric.hi(r))) - 6, "text-anchor": "middle", class: "endlabel"}, svg).textContent =
        fmt(metric.value(r), metric.value(r) >= 10 ? Math.min(1, metric.digits) : metric.digits);   /* fits a column */
      const hit = el("rect", {x: bx - GAP, y: M.t, width: BAR + 2 * GAP, height: H - M.t - M.b, fill: "transparent", tabindex: 0}, svg);
      const show = () => {
        tip.replaceChildren();
        html("div", "t", s.title, tip);
        const row = html("div", "row", undefined, tip);
        keyed(row, r.color);
        html("b", null, metric.tip(r), row);
        html("span", null, r.n > 1 ? `${r.title}, ${rangeText(r)}` : `${r.title}, ${fmt(r.wall)} s`, row);
        placeTip(tip, svg, (bx + BAR) / (W / svg.getBoundingClientRect().width) + svg.offsetLeft);
      };
      hit.addEventListener("pointermove", show); hit.addEventListener("focus", show);
      hit.addEventListener("pointerleave", () => hideTip(tip)); hit.addEventListener("blur", () => hideTip(tip));
    });
    const label = el("text", {x: M.l + si * band + band / 2, y: H - M.b + 16, "text-anchor": "middle", class: "endlabel"}, svg);
    label.textContent = s.title;
    if (runs.length > 1) {
      const sub = el("text", {x: M.l + si * band + band / 2, y: H - M.b + 32, "text-anchor": "middle"}, svg);
      sub.textContent = `${runs[0].name} : ${fmt(metric.value(runs[0]) / metric.value(runs[1]), 2)}× ${runs[1].name}`;
    }
  });
}

// throughput against ratio : where --adapt lands among fixed levels
function scatter(section, runs) {
  const card = html("div", "card", undefined, section);
  html("h2", null, "Throughput and compression ratio", card);
  html("p", "note", "Each point is a binary and its arguments (median run). Up is better compression, right is faster : " +
       "a good --adapt run lands near the top right of fixed levels.", card);
  legend(card, runs, "swatch");
  const svg = el("svg", {}, card), tip = html("div", "tooltip", undefined, card);
  const W = 900, H = 260, M = {l: 52, r: 24, t: 12, b: 36};
  svg.setAttribute("viewBox", `0 0 ${W} ${H}`);
  const xs = runs.map(r => r.throughput), ys = runs.map(r => r.ratio);
  const xMax = Math.max(...xs) * 1.08;
  const yLo = Math.min(...ys), yHi = Math.max(...ys), pad = (yHi - yLo) * 0.15 || yHi * 0.05;
  const y0 = Math.max(0, yLo - pad), y1 = yHi + pad;
  const x = v => M.l + v / xMax * (W - M.l - M.r);
  const y = v => H - M.b - (v - y0) / (y1 - y0) * (H - M.t - M.b);
  for (const v of niceTicks(xMax, 6)) {
    el("line", {x1: x(v), x2: x(v), y1: M.t, y2: H - M.b, stroke: v === 0 ? "var(--axis)" : "var(--grid)", "stroke-width": 1}, svg);
    el("text", {x: x(v), y: H - M.b + 16, "text-anchor": "middle"}, svg).textContent = fmt(v, 0);
  }
  el("text", {x: W - M.r, y: H - 4, "text-anchor": "end"}, svg).textContent = "MiB/s";
  for (let i = 0; i <= 4; i++) {
    const v = y0 + (y1 - y0) * i / 4;
    el("line", {x1: M.l, x2: W - M.r, y1: y(v), y2: y(v), stroke: "var(--grid)", "stroke-width": 1}, svg);
    el("text", {x: M.l - 6, y: y(v) + 4, "text-anchor": "end"}, svg).textContent = fmt(v, 2);
  }
  for (const r of runs) {
    const cx = x(r.throughput), cy = y(r.ratio);
    el("circle", {cx, cy, r: 5, fill: r.color, stroke: "var(--surface-1)", "stroke-width": 2}, svg);
    el("text", {x: cx + 9, y: cy + 4, class: "endlabel"}, svg).textContent = r.title;
    const hit = el("circle", {cx, cy, r: 12, fill: "transparent", tabindex: 0}, svg);
    const show = () => {
      tip.replaceChildren();
      const row = html("div", "row", undefined, tip);
      keyed(row, r.color);
      html("b", null, `${fmt(r.throughput)} MiB/s, ratio ${fmt(r.ratio, 3)}`, row);
      html("span", null, r.title, row);
      placeTip(tip, svg, (cx + 12) / (W / svg.getBoundingClientRect().width) + svg.offsetLeft);
    };
    hit.addEventListener("pointermove", show); hit.addEventListener("focus", show);
    hit.addEventListener("pointerleave", () => hideTip(tip)); hit.addEventListener("blur", () => hideTip(tip));
  }
}

function scenarioSection(container, s) {
  const section = html("section", null, undefined, container);
  if (scenarios.length > 1) html("h2", "scenario-title", s.title, section);
  html("p", "sub", s.description, section);
  const runs = s.groups;

  // tiles : average throughput of each group ; the first adaptive group is compared with the other ones
  const tiles = html("div", "tiles", undefined, section);
  const firstAdapt = runs.find(r => r.adaptive);
  for (const r of runs) {
    const tile = html("div", "tile", undefined, tiles);
    keyed(html("div", "label", undefined, tile), r.color, `${r.title} · avg throughput`);
    html("small", null, " MiB/s", html("div", "value", fmt(r.throughput), tile));
    html("div", "delta", `ratio ${fmt(r.ratio, 2)} · ` + (r.n > 1 ? rangeText(r) : `${fmt(r.wall, 1)} s`), tile).style.color = "var(--text-secondary)";
    if (r === firstAdapt) {
      for (const other of runs.filter(o => o.adaptive && o !== r)) {
        const change = r.throughput / other.throughput, same = Math.abs(change - 1) < 0.02, up = change > 1;
        const d = html("div", "delta", `${same ? "≈" : up ? "▲" : "▼"} ${fmt(change, 2)}× ${other.title}`, tile);
        d.style.color = same ? "var(--text-secondary)" : up ? "var(--delta-good)" : "var(--delta-bad)";
      }
    }
  }

  const repeated = runs.some(r => r.n > 1) ? " Repeated runs : the median run is drawn." : "";
  const inCard = html("div", "card", undefined, section);
  html("h2", null, "Input processed over time", inCard);
  html("p", "note", "Cumulative MiB of input. The slope is the throughput : steeper and shorter is faster." + repeated, inCard);
  const inSeries = runs.map(r => ({title: r.title, color: r.color, pts: processed(r), run: r}));
  legend(inCard, inSeries);
  lineChart(inCard, inSeries, {
    height: 260, step: false,
    yMin: () => 0, yMax: ss => Math.max(...ss.flatMap(x => x.pts.map(p => p[1])), 1) * 1.05,
    yTicks: (lo, hi) => niceTicks(hi, 5), yFormat: v => fmt(v, 0),
    tipFormat: v => `${fmt(v, 0)} MiB`,
    endLabel: x => `${x.title}: ${fmt(x.run.wall, x.run.wall < 10 ? 1 : 0)} s`,
  });

  scatter(section, runs);

  const tpCard = html("div", "card", undefined, section);
  html("h2", null, "Input throughput over time", tpCard);
  html("p", "note", `MiB/s of input, ${fmt(s.window, 1)} s moving average.` +
       (s.inRate > 0 ? " The horizontal line marks the input rate limit." : "") + repeated, tpCard);
  const tpSeries = runs.map(r => ({title: r.title, color: r.color, pts: throughput(r, s.window), run: r}));
  // cap the axis, so that the initial burst filling zstd's buffers doesn't flatten the rest
  const values = tpSeries.flatMap(x => x.pts.map(p => p[1])).sort((a, b) => a - b);
  const cap = Math.max(s.inRate * 1.1, (values[Math.floor(values.length * 0.97)] || 0) * 1.25, 1);
  const peak = values[values.length - 1] || 0;
  legend(tpCard, tpSeries);
  lineChart(tpCard, tpSeries, {
    height: 300, step: false,
    yMin: () => 0,
    yMax: () => Math.min(cap, peak * 1.05) || 1,
    clipNote: peak > cap ? `peaks up to ${fmt(peak, 0)} MiB/s clipped` : null,
    yTicks: (lo, hi) => niceTicks(hi, 5), yFormat: v => fmt(v, 0),
    tipFormat: v => `${fmt(v)} MiB/s`,
    endLabel: x => `${x.title}: ${fmt(x.run.throughput)} avg`,
    refLine: s.inRate > 0 ? {value: s.inRate, label: `input limit ${fmt(s.inRate, 0)} MiB/s`} : null,
  });

  const lvSeries = runs.filter(r => r.adaptive).map(r => ({title: r.title, color: r.color, pts: levelSteps(r), run: r}));
  if (lvSeries.length) {
    const lvCard = html("div", "card", undefined, section);
    html("h2", null, "Compression level over time", lvCard);
    html("p", "note", "Adaptive runs only. Fixed level references stay at their level.", lvCard);
    legend(lvCard, lvSeries);
    lineChart(lvCard, lvSeries, {
      height: 200, step: true,
      yMin: ss => Math.min(0, ...ss.flatMap(x => x.pts.map(p => p[1]))),
      yMax: ss => Math.max(...ss.flatMap(x => x.pts.map(p => p[1])), 1) + 1,
      yTicks: (lo, hi) => { const t = []; const step = Math.max(1, Math.ceil((hi - lo) / 6)); for (let v = lo; v <= hi; v += step) t.push(v); return t; },
      yFormat: v => `L${v}`, tipFormat: v => `L${v}`,
      endLabel: x => `${x.title}: L${x.pts[x.pts.length - 1][1]}`,
    });
  }

  // table view
  const tCard = html("div", "card", undefined, section);
  html("h2", null, "Summary", tCard);
  html("p", "note", "Average throughput = input size / wall time. Efficiency = I/O limit / wall time, " +
       "where the I/O limit is the time the run would take if compression was never the bottleneck.", tCard);
  const table = html("table", null, undefined, tCard);
  const head = html("tr", null, undefined, html("thead", null, undefined, table));
  for (const h of ["binary", "args", "run", "wall", "avg MiB/s", "I/O limit", "efficiency", "ratio", "levels", "mean level"]) html("th", null, h, head);
  const body = html("tbody", null, undefined, table);
  for (const r of s.runs) {
    const tr = html("tr", null, undefined, body);
    for (const v of [r.name, r.label, `${(r.repetition || 0) + 1}`, `${fmt(r.wall)} s`, fmt(r.throughput), r.io_limit > 0 ? `${fmt(r.io_limit)} s` : "-",
                     r.efficiency === null ? "-" : `${fmt(r.efficiency * 100, 0)}%`, fmt(r.ratio, 3), r.level_span, r.level_mean])
      html("td", null, v, tr);
  }
}

if (scenarios.length > 1) {
  overview(document.getElementById("overview"), {
    title: "Average throughput of --adapt, per scenario", digits: 1,
    note: "MiB/s of input : input size / wall time. Higher is better. With repeated runs, columns show the median, and whiskers the range.",
    value: r => r.throughput, lo: r => r.lo, hi: r => r.hi, tip: r => `${fmt(r.throughput)} MiB/s`,
  });
  overview(document.getElementById("overview"), {
    title: "Compression ratio of --adapt, per scenario", digits: 2,
    note: "Input size / compressed size, of the median run. Higher is better. Whiskers show the range over repeated runs.",
    value: r => r.ratio, lo: r => r.ratioLo, hi: r => r.ratioHi, tip: r => `ratio ${fmt(r.ratio, 3)}`,
  });
}
for (const s of scenarios) scenarioSection(document.getElementById("scenarios"), s);
</script>
</body>
</html>
"""


if __name__ == "__main__":
    main()
