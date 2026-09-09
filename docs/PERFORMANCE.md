# Performance

Run `python3 tools/benchmark.py` to generate four temporary 30-second 192 kbps
MP3 fixtures and compare cached and uncached Apply paths. It also reports the
standalone SHA-256 fingerprint cost so cache-validation I/O remains visible.
The benchmark writes only beneath the system temporary directory.

Full-file ffmpeg analysis and decoded verification use a deadline of twice the
probed media duration, with a five-minute minimum. Short probes and tools keep
the five-minute fixed deadline; missing or invalid durations use that default.

The default batch policy uses half the logical CPUs, capped at four workers.
Each worker can launch CPU- and I/O-heavy ffmpeg decodes, so higher fan-out was
intentionally avoided to preserve responsiveness and reduce disk contention.

## 2026-08-20 remediation measurement

Measured on arm64 macOS with Python 3.14.7, ffmpeg 9.0.1, mp3rgain 3.2.0, and
four workers:

| Path | Wall time |
| --- | ---: |
| Analyze four tracks | 0.181 s |
| Apply with versioned dry-run cache | 0.486 s |
| Apply without cache (comparison baseline) | 0.659 s |

The cache avoided 0.173 seconds (26.3% of uncached Apply time) for these short
fixtures. The relative benefit should grow with track duration because the
skipped loudness/true-peak analysis decodes the complete source. Compare future
results on the same machine; synthetic fixtures are useful for regression
detection, not user-library throughput claims.

## 2026-09-09 safety and UI remediation measurement

Measured on arm64 macOS with Python 3.14.7 and four workers, after the test suite
and app build completed. The benchmark now requires every fixture to normalize
successfully, so a failed verification cannot appear as a speed improvement.

| Path | Wall time |
| --- | ---: |
| Analyze four 30-second tracks | 0.857 s |
| Fingerprint all four inputs | 0.002 s |
| Apply with fingerprint-validated cache | 1.977 s |
| Apply without cache | 2.771 s |

Cache reuse saved 0.794 seconds (28.7% of uncached Apply time). Verification now
uses the exact MP3 gain multiplier, checks finite samples with tight absolute
and relative tolerances, and rejects decoder errors. These checks do more work
than the previous permissive comparison; this is not a claim that the entire
normalization pipeline became faster.

The native AppDelegate regression workload applied 5,000 row results in 0.087
seconds, with exactly 5,000 status-string measurements. Previously each event
rescanned the visible list. Row lookup and width updates are now incremental;
filter changes and final refreshes still recompute the full width. This measures
native row-update logic without a visible window, not end-to-end rendering or
human interaction latency.

Run `python3 -m pytest tests/test_native_app.py -s` for that native workload.
Tests use temporary fixtures and do not launch the personal application or
sweep its output folders.
