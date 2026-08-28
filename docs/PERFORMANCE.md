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
