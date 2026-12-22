# Performance measurements

Run `python3 tools/benchmark.py` to generate four temporary 30-second 192 kbps
MP3 fixtures and compare normalization with and without cached analysis. The
benchmark also reports SHA-256 fingerprint time. It requires every fixture to
normalize successfully and writes only beneath the system temporary directory.
Normalizing replaces its input, so each timed run gets fresh copies of the fixtures.

Record the source revision, Mac architecture, Python version, ffmpeg version,
and mp3rgain version with each result. Compare runs on the same machine and
dependency versions. The uncached run follows the cached run and may benefit
from the operating system's warmed file cache. These short synthetic fixtures do not measure throughput
for a music library. Cached normalization still decodes and verifies the full
candidate and its trial undo; the cache saves source loudness and true-peak
measurements.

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
