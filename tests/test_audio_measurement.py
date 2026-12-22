"""Loudness measurement and the decoded sample comparison that verifies output."""

from __future__ import annotations

import math
import struct
import subprocess
import sys
from unittest.mock import patch

import lufspot_core as C
import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

TOOLS = {"ffmpeg": "ffmpeg", "env": {}}
CHUNK = C.REENCODE_CHUNK_SAMPLES


# ---------------------------------------------------------------------------
# Integrated loudness
# ---------------------------------------------------------------------------

def _loudness(stdout, returncode=0, stderr=b""):
    proc = subprocess.CompletedProcess(["ffmpeg"], returncode, stdout, stderr)
    with patch.object(C, "_run", return_value=proc):
        return C.measure_integrated_lufs("input", TOOLS)


def test_loudness_uses_the_last_running_value():
    assert _loudness(
        b"frame:0    pts:0       pts_time:0\nlavfi.r128.I=-70.000\n"
        b"frame:1    pts:4410    pts_time:0.1\nlavfi.r128.I=-18.204\n"
    ) == -18.204


@pytest.mark.parametrize("stdout", [
    b"", b"lavfi.r128.I=-70.000\n", b"lavfi.r128.I=nan\n", b"lavfi.r128.I=-inf\n",
])
def test_silent_or_too_short_audio_has_a_clear_error(stdout):
    with pytest.raises(C.ToolError, match=r"could not be measured\. The file may be silent\."):
        _loudness(stdout)


def test_loudness_above_the_filter_range_is_not_a_measurement():
    with pytest.raises(C.ToolError, match="too loud"):
        _loudness(b"lavfi.r128.I=10.000\n")


@pytest.mark.parametrize("stdout", [
    b"lavfi.r128.I=-18.2\nlavfi.r128.I=",      # value missing
    b"lavfi.r128.I=-18.204\nlavfi.r128.I=-1",  # value cut short
    b"lavfi.r128.I=-18.204",                   # line cut short
    b"lavfi.r128.I=-18.204\nframe:9 pts:9 pts_time:0.9\n",
    b"lavfi.r128.I=abc\n",
    b"unrelated\n",
])
def test_incomplete_loudness_output_is_rejected(stdout):
    with pytest.raises(C.ToolError, match="returned no measurement"):
        _loudness(stdout)


def test_failed_loudness_tool_is_rejected_despite_a_value():
    with pytest.raises(C.ToolError, match=r"exit code 1\): broken"):
        _loudness(b"lavfi.r128.I=-18.204\n", returncode=1, stderr=b"broken")


def test_tail_output_keeps_only_the_final_bytes():
    script = (
        "import sys\n"
        "for _ in range(200): sys.stdout.write('x' * 65536)\n"
        "sys.stdout.write('last')\n"
        "sys.stderr.write('diagnostic')\n"
    )
    proc = C._run({"env": {}}, [sys.executable, "-c", script], stdout_tail=16)
    assert proc.returncode == 0
    assert proc.stdout == b"x" * 12 + b"last"
    assert proc.stderr == b"diagnostic"


def test_tail_output_still_times_out():
    script = "import time\nwhile True: print('x' * 1000, flush=True); time.sleep(0.01)\n"
    with pytest.raises(C.ToolError, match="Loudness analysis timed out after 1 seconds"):
        C._run({"env": {}}, [sys.executable, "-c", script], timeout=1,
               operation="Loudness analysis", stdout_tail=16)
    assert not C._active_processes


@pytest.mark.integration
@pytest.mark.parametrize("rate,channels", [
    (22050, 2), (44100, 1), (44100, 2), (48000, 2),
])
def test_reference_tone_loudness(tools, tmp_path, rate, channels):
    # BS.1770: a 997 Hz tone in one channel reads 3.01 LU below its peak level.
    # Two identical channels add 3.01 LU. WAV avoids LAME's default level change.
    path = tmp_path / "tone.wav"
    tone = "|".join(["0.1*sin(2*PI*997*t)"] * channels)
    subprocess.run([tools["ffmpeg"], "-v", "error", "-f", "lavfi", "-i",
                    f"aevalsrc={tone}:s={rate}:d=10", str(path)], check=True)
    expected = -20 - 3.01 + 10 * math.log10(channels)
    assert C.measure_integrated_lufs(str(path), tools) == pytest.approx(expected, abs=0.05)


@pytest.mark.integration
@pytest.mark.parametrize("rate", [8000, 11025, 16000, 22050, 32000, 44100])
def test_loudness_does_not_depend_on_sample_rate(tools, tmp_path, rate):
    # Tones near the weighting filter's shelf expose errors at low sample rates.
    readings = []
    for sample_rate in (48000, rate):
        path = tmp_path / f"{sample_rate}.wav"
        subprocess.run([tools["ffmpeg"], "-v", "error", "-y", "-f", "lavfi", "-i",
                        "aevalsrc=0.1*sin(2*PI*1700*t)+0.1*sin(2*PI*2900*t):"
                        f"s={sample_rate}:d=5", str(path)], check=True)
        readings.append(C.measure_integrated_lufs(str(path), tools))
    assert readings[1] == pytest.approx(readings[0], abs=0.03)


@pytest.mark.integration
@pytest.mark.parametrize("source,duration", [
    ("anullsrc=r=44100:cl=stereo", 3), ("sine=frequency=440", 0.03), ("sine=frequency=440", 0.25),
])
def test_silent_and_very_short_files_fail_analysis(tools, tmp_path, source, duration):
    path = tmp_path / "input.mp3"
    subprocess.run([tools["ffmpeg"], "-v", "error", "-f", "lavfi", "-i", source,
                    "-t", str(duration), "-c:a", "libmp3lame", str(path)], check=True)
    result = C.analyze(str(path), tools)
    assert result["ok"] is False
    assert result["error"] == "Loudness could not be measured. The file may be silent."


# ---------------------------------------------------------------------------
# Decoded sample comparison
# ---------------------------------------------------------------------------

def _pack(values):
    return struct.pack(f"<{len(values)}f", *values)


def _float32(value):
    return struct.unpack("<f", struct.pack("<f", value))[0]


def _compare(original, result, steps=0):
    """Run the comparison on byte streams, split into chunks like the decoder's."""
    size = CHUNK * 4
    streams = [
        iter([data[i:i + size] for i in range(0, len(data), size)]) for data in (original, result)
    ]
    with patch.object(C, "_decode_raw_stream", side_effect=streams):
        return C.no_reencode_detected(
            "a", "b", steps * C.STEP_DB, {}, sample_rates=(44100, 44100))


def _scalar_match(original, result, gain):
    """The tolerance rule written for one sample at a time."""
    for (a,), (b,) in zip(struct.iter_unpack("<f", original), struct.iter_unpack("<f", result),
                          strict=True):
        if not math.isfinite(a) or not math.isfinite(b):
            return False
        expected = a * gain
        if abs(b - expected) > C.REENCODE_ABS_TOL + C.REENCODE_REL_TOL * abs(expected):
            return False
    return True


POSITIONS = [0, 1, CHUNK - 1, CHUNK, CHUNK + CHUNK // 2, 2 * CHUNK - 1, 2 * CHUNK, 2 * CHUNK + 6]


@pytest.mark.parametrize("position", POSITIONS)
@pytest.mark.parametrize("value", [0.2501, math.nan, -math.nan, math.inf, -math.inf])
@pytest.mark.parametrize("stream", ["original", "result", "both"])
def test_one_bad_sample_anywhere_is_rejected(position, value, stream):
    count = 2 * CHUNK + 7
    clean = _pack([0.25] * count)
    changed = bytearray(clean)
    changed[4 * position:4 * position + 4] = struct.pack("<f", value)
    assert _compare(clean, clean) is True
    original = bytes(changed) if stream != "result" else clean
    result = bytes(changed) if stream != "original" else clean
    # The same finite value in both streams is not a change.
    assert _compare(original, result) is (stream == "both" and math.isfinite(value))


@pytest.mark.parametrize("sample", [0.0, 1e-7, 0.01, -0.5, 1.5])
@pytest.mark.parametrize("steps", [-6, 0, 3])
@pytest.mark.parametrize("direction", [1, -1])
def test_tolerance_limits(sample, steps, direction):
    gain = 2 ** (steps / 4)
    expected = _float32(sample) * gain
    tolerance = C.REENCODE_ABS_TOL + C.REENCODE_REL_TOL * abs(expected)
    inside = _pack([_float32(expected + direction * tolerance * 0.99)])
    outside = _pack([_float32(expected + direction * tolerance * 1.01)])
    assert _compare(_pack([sample]), inside, steps) is True
    assert _compare(_pack([sample]), outside, steps) is False


@given(st.data())
@settings(max_examples=300, deadline=None)
def test_comparison_matches_the_scalar_rule_at_the_limit(data):
    finite = st.floats(width=32, allow_nan=False, allow_infinity=False,
                       min_value=-1024, max_value=1024)
    gain = 2 ** (data.draw(st.integers(-C.MAX_STEPS, C.MAX_STEPS)) / 4)
    original, result = [], []
    for sample in data.draw(st.lists(finite, min_size=1, max_size=9)):
        expected = sample * gain
        tolerance = C.REENCODE_ABS_TOL + C.REENCODE_REL_TOL * abs(expected)
        offset = data.draw(st.sampled_from([0, 0, 0.999999, -0.999999, 1, -1, 1.000001]))
        original.append(sample)
        result.append(_float32(expected + offset * tolerance))
    a, b = _pack(original), _pack(result)
    assert C._chunk_matches_gain(a, b, gain) is _scalar_match(a, b, gain)


@pytest.mark.parametrize("original,result", [(8, 4), (4, 8), (3, 3), (5, 4)])
def test_unequal_or_partial_chunks_never_match(original, result):
    assert C._chunk_matches_gain(bytes(original), bytes(result), 1.0) is False


def test_absolute_tolerance_can_be_set_per_call():
    silence, result = _pack([0.0]), _pack([5e-6])
    assert C._chunk_matches_gain(silence, result, 1.0) is False
    assert C._chunk_matches_gain(silence, result, 1.0, abs_tol=4e-6) is False
    assert C._chunk_matches_gain(silence, result, 1.0, abs_tol=6e-6) is True


def test_incomplete_streams_are_rejected():
    samples = _pack([0.25] * (CHUNK + 3))
    assert _compare(samples, samples[:-4]) is False
    assert _compare(samples[:-4], samples) is False
    assert _compare(samples, samples[:CHUNK * 4]) is False
    assert _compare(samples[:-1], samples[:-1]) is False
    assert _compare(b"", b"") is False


def test_missing_accelerate_stops_before_processing_and_never_verifies():
    samples = _pack([0.25] * 4)
    with patch.object(C, "_VDSP", None):
        with pytest.raises(C.ToolError, match="Audio verification is unavailable"):
            C.find_tools()
        assert _compare(samples, samples) is None


@pytest.mark.parametrize("library", [OSError("not found"), object()])
def test_accelerate_load_failure_is_detected(library):
    outcome = {"side_effect": library} if isinstance(library, OSError) else {"return_value": library}
    with patch.object(C.ctypes, "CDLL", **outcome):
        assert C._load_vdsp() is None
