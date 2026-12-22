#!/usr/bin/env python3
"""Reproducible temporary-file benchmark for LUFSpot's batch pipeline."""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / "backend/lufspot_core.py"
# Decoder rounding error grows with level and gain, and verification can refuse a
# correct result because of it. Reducing quiet tracks stays well inside the limit.
TARGET = -30


def load_core(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Cannot load a benchmark backend from {path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def elapsed(callable_):
    started = time.perf_counter()
    value = callable_()
    return time.perf_counter() - started, value


def make_tracks(tools, root, count, seconds, bitrate):
    """Generate quiet stereo noise tracks that all need a reduction to reach TARGET."""
    sources = []
    for index in range(count):
        source = root / f"track_{index}.mp3"
        subprocess.run(
            [
                tools["ffmpeg"], "-y", "-hide_banner", "-loglevel", "error",
                "-f", "lavfi", "-i",
                f"anoisesrc=color=pink:amplitude={0.25 + 0.05 * (index % 4):.2f}:"
                f"duration={seconds}:sample_rate=44100:seed={index + 1}",
                "-ac", "2", "-c:a", "libmp3lame", "-b:a", f"{bitrate}k", str(source),
            ],
            check=True,
            env=tools["env"],
        )
        sources.append(str(source))
    return sources


def measure(core, tools, sources, folder):
    """Time one pass of every operation and require verified results."""
    first = sources[:1]
    timings = {}

    def timed(name, callable_):
        timings[name], value = elapsed(callable_)
        return value

    def fresh_copies(name, paths):
        # Normalizing replaces its inputs, so every timed run needs its own.
        copies = folder / name
        copies.mkdir()
        return [shutil.copy2(path, copies) for path in paths]

    def normalized(name, paths, **options):
        rows = timed(name, lambda: core.process_paths(paths, tools, target_lufs=TARGET, **options))
        if len(rows) != len(paths) or any(
            row["status"] not in {"NORMALIZED", "CAP_NORMALIZED"} for row in rows
        ):
            raise RuntimeError(f"Benchmark normalization failed: {rows}")
        return rows

    timed("fingerprint_batch", lambda: [core.input_fingerprint(path) for path in sources])
    timed("loudness_one", lambda: core.measure_integrated_lufs(sources[0], tools))
    timed("true_peak_one", lambda: core.measure_true_peak(sources[0], tools))
    timed("analyze_one", lambda: core.preview_paths(first, tools, target_lufs=TARGET))
    row = normalized("normalize_one", fresh_copies("one", first))[0]
    matches = timed("sample_comparison_one", lambda: core.no_reencode_detected(
        first[0], row["input_path"], float(row["actual_mp3_gain_db"]), tools))
    if matches is not True:
        raise RuntimeError("Benchmark sample comparison failed")
    cached_sources = fresh_copies("cached", sources)
    uncached_sources = fresh_copies("uncached", sources)
    preview = timed("analyze_batch", lambda: core.preview_paths(cached_sources, tools, target_lufs=TARGET))
    cache = {
        os.path.realpath(row["input_path"]): row["_analysis_cache_entry"]
        for row in preview if row.get("_analysis_cache_entry")
    }
    normalized("normalize_batch_cached", cached_sources, analysis_cache=cache)
    normalized("normalize_batch_uncached", uncached_sources)
    return timings


def positive(value):
    number = int(value)
    if number < 1:
        raise argparse.ArgumentTypeError("must be at least 1")
    return number


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tracks", type=positive, default=4)
    parser.add_argument("--seconds", type=positive, default=30, help="Length of each track")
    parser.add_argument("--bitrate", type=positive, default=192, help="MP3 bitrate in kbps")
    parser.add_argument("--runs", type=positive, default=1)
    parser.add_argument(
        "--baseline", type=Path,
        help="An earlier lufspot_core.py to measure in alternation with the current one",
    )
    args = parser.parse_args()

    cores = {"current": load_core("lufspot_core", CORE)}
    if args.baseline:
        cores = {"baseline": load_core("lufspot_core_baseline", args.baseline), **cores}
    tools = cores["current"].find_tools()
    samples: dict[str, list[dict[str, float]]] = {name: [] for name in cores}
    loads = []
    with tempfile.TemporaryDirectory(prefix="lufspot_bench_") as temp:
        root = Path(temp)
        sources = make_tracks(
            tools, root, args.tracks, args.seconds, args.bitrate)
        for run in range(args.runs):
            # Reverse the order every other run so neither side always goes first.
            order = list(cores)[::-1] if run % 2 else list(cores)
            for name in order:
                loads.append(round(os.getloadavg()[0], 1))
                with tempfile.TemporaryDirectory(dir=root) as folder:
                    samples[name].append(measure(cores[name], tools, sources, Path(folder)))
    print(json.dumps({
        "tracks": args.tracks,
        "duration_seconds_each": args.seconds,
        "bitrate_kbps": args.bitrate,
        "workers": min(max(1, ((os.cpu_count() or 2) + 1) // 2), args.tracks, 4),
        "runs": args.runs,
        "load_average_before_each_pass": loads,
        "seconds": {
            name: {
                key: {
                    "median": round(statistics.median(run[key] for run in runs), 3),
                    "min": round(min(run[key] for run in runs), 3),
                    "max": round(max(run[key] for run in runs), 3),
                }
                for key in runs[0]
            }
            for name, runs in samples.items()
        },
    }, indent=2))


if __name__ == "__main__":
    main()
