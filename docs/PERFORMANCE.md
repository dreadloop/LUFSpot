# Performance measurements

Run `python3 tools/benchmark.py` to time analysis, normalization, and their main
steps on one track and on a batch. It generates four temporary 30-second 192 kbps
stereo MP3s, requires every one to normalize successfully, and writes only beneath
the system temporary directory. The tracks are quiet and are reduced to -30 LUFS.
Normalizing replaces its input, so each timed run gets fresh copies of the tracks.

Short tracks hide differences, because starting the tools takes a larger share of the
time. To compare a change with an earlier revision, use longer tracks and `--baseline`,
which alternates between the two backends and reverses their order every other run. The
baseline must accept the same `preview_paths` and `process_paths` arguments. This example
compares uncommitted changes with the last commit:

```sh
git show HEAD:backend/lufspot_core.py > /tmp/baseline_core.py
python3 tools/benchmark.py --seconds 120 --bitrate 320 --runs 3 \
    --baseline /tmp/baseline_core.py
```

The output has the median, minimum, and maximum for each step, and the load average
before each pass. Record the source revision, Mac architecture, Python version, ffmpeg
version, and mp3rgain version with each result. Compare runs on the same machine and
dependency versions. The uncached run follows the cached run and may benefit from the
operating system's warmed file cache. Synthetic tracks do not measure throughput for a
music library. Cached normalization still decodes and verifies the full
candidate and its trial undo; the cache saves source loudness and true-peak measurements.

## Loudness and sample comparison

Medians of three alternating runs, in seconds, comparing ffmpeg's `loudnorm` filter and
a Python sample loop with the `ebur128` filter and Accelerate. The tracks were four
2-minute 320 kbps MP3s, on an M1 Pro with ffmpeg 9.1 and Python 3.15. Other work kept
the load average between 10 and 17, so the ranges are wide. These runs predate in-place
replacement and its trial undo.

| Step | Before (range) | After (range) |
|---|---|---|
| Loudness, one track | 4.09 (4.04 to 4.30) | 0.23 (0.20 to 0.51) |
| Sample comparison, one track | 1.97 (1.96 to 2.06) | 0.32 (0.30 to 0.38) |
| Analyze one track | 5.33 (5.18 to 7.22) | 1.75 (1.28 to 1.78) |
| Normalize one track | 12.60 (12.41 to 13.22) | 4.27 (2.91 to 4.30) |
| Analyze four tracks | 5.69 (5.67 to 5.74) | 2.83 (1.64 to 3.15) |
| Normalize four tracks, cached analysis | 12.98 (12.81 to 12.98) | 2.88 (2.20 to 3.91) |
| Normalize four tracks | 23.47 (19.48 to 24.40) | 5.57 (3.80 to 8.35) |

With both included, three runs on four 1-minute tracks gave median speedups of 2.4 times for
analyzing the batch, 2.8 times for normalizing it, and 4.0 times with cached analysis. The
load average was 86 to 141, so treat those as rough.

True peak did not change and is now the slowest analysis step.

Loudness is measured after resampling to 48 kHz, the rate at which BS.1770 defines its
weighting filter. On 138 generated files this stayed within 0.03 LU of a separate
BS.1770 implementation. Without resampling, `ebur128` read up to 0.25 LU high at low
sample rates. `loudnorm` was off by up to 0.46 LU on tracks of a few seconds, because it
measures about the last three seconds twice.

## Limits

The default batch uses half the logical CPUs, rounded up, with a maximum of four workers
and no more workers than tracks. Each worker can run ffmpeg decodes, so additional
workers can increase CPU and disk contention.

Full-file ffmpeg analysis and decoded verification use a deadline of twice the
probed media duration, with a five-minute minimum. Short probes and gain commands
use a five-minute deadline. Missing or invalid durations use that same default.

Run `python3 -m pytest tests/test_native_app.py -s` for the native table workload.
It applies 5,000 row results and checks that status-string measurements scale
with the number of updates. This exercises AppDelegate logic and layout in an
isolated test process, not interactive rendering speed. Tests use temporary
fixtures and isolated settings.
