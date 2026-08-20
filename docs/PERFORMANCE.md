# Performance

Run `python3 tools/benchmark.py` to generate four temporary 3-second 192 kbps
MP3 fixtures and compare cached and uncached Apply paths. The benchmark writes
only beneath the system temporary directory.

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
