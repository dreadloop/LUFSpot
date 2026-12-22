#!/usr/bin/env python3
"""Reproducible temporary-file benchmark for LUFSpot's batch pipeline."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "backend"))

import lufspot_core as C  # noqa: E402


def elapsed(callable_):
    started = time.perf_counter()
    value = callable_()
    return time.perf_counter() - started, value


def main():
    tools = C.find_tools()
    ffmpeg = tools["ffmpeg"]
    environment = tools["env"]
    assert isinstance(ffmpeg, str) and isinstance(environment, dict)
    duration_seconds = 30
    with tempfile.TemporaryDirectory(prefix="lufspot_bench_") as temp:
        root = Path(temp)
        sources = []
        for index, volume in enumerate((0.15, 0.25, 0.4, 0.65)):
            source = root / f"track_{index}.mp3"
            subprocess.run(
                [
                    ffmpeg, "-y", "-hide_banner", "-loglevel", "error",
                    "-f", "lavfi", "-i",
                    f"sine=frequency=440:duration={duration_seconds}:sample_rate=44100",
                    "-af", f"volume={volume}", "-c:a", "libmp3lame", "-b:a", "192k",
                    str(source),
                ],
                check=True,
                env=environment,
            )
            sources.append(str(source))

        fingerprint_seconds, _ = elapsed(
            lambda: [C.input_fingerprint(source) for source in sources]
        )

        def fresh_copies(name):
            # Normalizing replaces its inputs, so every run needs its own.
            folder = root / name
            folder.mkdir()
            return [shutil.copy2(source, folder) for source in sources]

        cached_sources = fresh_copies("cached")
        uncached_sources = fresh_copies("uncached")
        analyze_seconds, preview = elapsed(lambda: C.preview_paths(cached_sources, tools))
        cache = {
            os.path.realpath(row["input_path"]): row["_analysis_cache_entry"]
            for row in preview if row.get("_analysis_cache_entry")
        }
        cached_seconds, cached_result = elapsed(
            lambda: C.process_paths(cached_sources, tools, analysis_cache=cache)
        )
        uncached_seconds, uncached_result = elapsed(
            lambda: C.process_paths(uncached_sources, tools)
        )
        for rows in (cached_result, uncached_result):
            if len(rows) != len(sources) or any(row["status"] not in {"NORMALIZED", "CAP_NORMALIZED"} for row in rows):
                raise RuntimeError(f"Benchmark normalization failed: {rows}")
        print(json.dumps({
            "tracks": len(sources),
            "duration_seconds_each": duration_seconds,
            "workers": min(max(1, ((os.cpu_count() or 2) + 1) // 2), len(sources), 4),
            "analyze_seconds": round(analyze_seconds, 3),
            "fingerprint_seconds": round(fingerprint_seconds, 3),
            "apply_cached_seconds": round(cached_seconds, 3),
            "apply_uncached_seconds": round(uncached_seconds, 3),
            "cache_saved_seconds": round(uncached_seconds - cached_seconds, 3),
        }, indent=2))


if __name__ == "__main__":
    main()
