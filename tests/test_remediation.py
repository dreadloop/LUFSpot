"""Behavioral regressions for replacement, measurement, cancellation and refresh."""

import math
import os
import signal
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path
from unittest.mock import Mock, patch

import lufspot_core as C
import lufspot_worker as W
import pytest


@pytest.mark.parametrize("method,args,stdout,stderr", [
    (C._probe_all, (), b'{"streams":[{"codec_type":"audio","codec_name":"mp3"}]}', b'partial probe'),
    (C._get_frame_count, (), b'417\n417\n', b'partial packets'),
    (C._get_sample_rate, (), b'{"streams":[{"codec_type":"audio","sample_rate":"44100"}]}', b'partial rate'),
    (C.measure_true_peak, (), b'', b'Peak level dB: -9.0\npartial measurement'),
])
def test_failed_tool_output_cannot_pass_measurement(method, args, stdout, stderr):
    tools = {"ffmpeg": "ffmpeg", "ffprobe": "ffprobe"}
    with patch.object(C, "_run", return_value=subprocess.CompletedProcess([], 1, stdout, stderr)):
        with pytest.raises(C.ToolError):
            if method is C.measure_true_peak:
                method("input", tools, sr=44100)
            else:
                method("input", tools, *args)


def test_sample_rate_ignores_stream_side_data():
    # ffprobe 9.0 lists ReplayGain side data that nobody asked for. Its CSV
    # output then ends the rate with a comma.
    def ffprobe(_tools, cmd, **_kwargs):
        rate = b'44100,\n' if any("csv" in part for part in cmd) else (
            b'{"streams":[{"codec_type":"audio","sample_rate":"44100","side_data_list":[{}]}]}')
        return subprocess.CompletedProcess(cmd, 0, rate, b"")
    with patch.object(C, "_run", side_effect=ffprobe):
        assert C._get_sample_rate("input", {"ffprobe": "ffprobe"}) == 44100


@pytest.mark.parametrize("samples", [[], [math.nan], [math.inf], [-math.inf]])
def test_decoded_correspondence_rejects_empty_and_nonfinite(samples):
    data = b"".join(struct.pack("<f", value) for value in samples)
    chunks = [data] if data else []
    with patch.object(C, "_get_sample_rate", return_value=44100), patch.object(C, "_decode_raw_stream", side_effect=[iter(chunks), iter(chunks)]):
        assert C.no_reencode_detected("a", "b", 0, {}) is False


def test_verification_messages_only_name_failed_checks(tmp_path):
    source = tmp_path / "a.mp3"
    source.write_bytes(b"source")
    analysis = {"ok": True, "integrated_lufs": -20, "true_peak_dbtp": -10, "probe_info": {"codec": "mp3"}}
    checks = {"true_peak_safe": False, "metadata_ok": True, "metadata_missing_frames": [],
              "metadata_changed_frames": [], "resulting_lufs": -14, "resulting_tp": 0}
    with patch.object(C, "analyze", return_value=analysis), patch.object(C, "apply_lossless_gain"), patch.object(C, "verify", return_value=(False, checks)):
        row = C.process_file(str(source), {})
    assert row["warnings"] == "Verification failed: true peak. The file was not changed."


def test_analyze_cache_refresh_and_failure_retry(tmp_path):
    path = tmp_path / "song.mp3"
    path.write_bytes(b"source")
    analysis = {"ok": True, "integrated_lufs": -20, "true_peak_dbtp": -10, "error": None, "probe_info": {"codec": "mp3"}}
    with patch.object(C, "analyze", return_value=analysis):
        first = C.preview_file(str(path), {})
    cache = {str(path): first["_analysis_cache_entry"]}
    with patch.object(C, "analyze", side_effect=AssertionError("cache should be used")):
        assert C.preview_file(str(path), {}, cache)["status"] == "READY"
    path.write_bytes(b"modified source")
    with patch.object(C, "analyze", return_value={"ok": False, "error": "damaged"}) as measure:
        assert C.preview_file(str(path), {}, cache)["status"] == "FAILED"
        measure.assert_called_once()
    with patch.object(C, "analyze", return_value=analysis) as measure:
        assert C.preview_file(str(path), {}, cache)["status"] == "READY"
        measure.assert_called_once()


def test_cancel_prevents_batch_submission():
    worker = Mock()
    with patch.object(C, "_cancelled", threading.Event()) as cancelled:
        cancelled.set()
        with pytest.raises(C.CancelledError):
            C._run_batch(["a"], worker, 1)
    worker.assert_not_called()


@pytest.mark.slow
@pytest.mark.parametrize("phase", ["gain", "decode", "analysis", "copy", "verification"])
def test_cancellation_reaps_tools_and_removes_candidates(tmp_path, phase):
    pid_path = tmp_path / "tool.pid"
    ready = tmp_path / "ready"
    tool = tmp_path / "tool"
    tool.write_text(
        f"#!{sys.executable}\nimport os,time,pathlib\n"
        f"pathlib.Path({str(pid_path)!r}).write_text(str(os.getpid()))\n"
        f"pathlib.Path({str(ready)!r}).touch()\n"
        "while True: time.sleep(0.1)\n"
    )
    tool.chmod(0o755)
    source = tmp_path / "source.mp3"
    source.write_bytes(b"original")
    script = f"""
import sys,time,pathlib
sys.path.insert(0, {str(Path(C.__file__).parent)!r})
import lufspot_core as C
C.install_signal_handlers()
tools = {{'env': {{}}, 'mp3rgain': {str(tool)!r}, 'ffmpeg': {str(tool)!r}}}
phase = {phase!r}
C.analyze = lambda *a, **k: {{'ok': True, 'integrated_lufs': -20, 'true_peak_dbtp': -10, 'probe_info': {{'codec': 'mp3'}}}}
if phase == 'copy':
    def copying(src, dst):
        pathlib.Path(dst).write_bytes(b'partial')
        pathlib.Path({str(ready)!r}).touch()
        while True:
            C._check_cancelled()
            time.sleep(0.02)
    C._copy_input = copying
if phase == 'verification':
    C.apply_lossless_gain = lambda src, dst, *a: pathlib.Path(dst).write_bytes(b'candidate')
    C.verify = lambda *a, **k: list(C._decode_raw_stream('unused', tools))
if phase in ('gain', 'copy', 'verification'):
    C.process_file({str(source)!r}, tools)
elif phase == 'decode':
    list(C._decode_raw_stream('unused', tools))
else:
    C.measure_integrated_lufs('unused', tools)
"""
    proc = subprocess.Popen([sys.executable, "-c", script], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        deadline = time.monotonic() + 8
        while not ready.exists() and proc.poll() is None and time.monotonic() < deadline:
            time.sleep(0.02)
        assert ready.exists()
        proc.send_signal(signal.SIGTERM)
        proc.communicate(timeout=8)
        assert proc.returncode == -signal.SIGTERM
        if pid_path.exists():
            with pytest.raises(ProcessLookupError):
                os.kill(int(pid_path.read_text()), 0)
        assert source.read_bytes() == b"original"
        assert not list(tmp_path.glob("*.lufspot_tmp"))
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.communicate()
        if pid_path.exists():
            try:
                os.kill(int(pid_path.read_text()), signal.SIGKILL)
            except ProcessLookupError:
                pass


@pytest.mark.integration
def test_quiet_reencode_cannot_pass_full_verification(tools, tmp_path):
    source, result = tmp_path / "source.mp3", tmp_path / "reencoded.mp3"
    subprocess.run([tools["ffmpeg"], "-v", "error", "-f", "lavfi", "-i",
                    "anoisesrc=amplitude=0.01:duration=4:seed=1", "-ar", "44100",
                    "-c:a", "libmp3lame", "-b:a", "192k", str(source)], check=True)
    subprocess.run([tools["ffmpeg"], "-v", "error", "-i", str(source), "-af", "volume=1.5dB",
                    "-c:a", "libmp3lame", "-b:a", "192k", str(result)], check=True)
    a = C.analyze(str(source), tools)
    ok, checks = C.verify(str(source), str(result), {"steps": 1, "orig_lufs": a["integrated_lufs"]}, tools)
    assert not ok
    assert checks["no_reencode"] is False


@pytest.mark.integration
@pytest.mark.parametrize("rate,channels,bitrate,steps", [(22050, 1, 64, 1), (44100, 2, 192, 6), (48000, 2, 320, -12)])
def test_exact_gain_correspondence_across_encodings(tools, tmp_path, rate, channels, bitrate, steps):
    source, result = tmp_path / "source.mp3", tmp_path / "result.mp3"
    subprocess.run([tools["ffmpeg"], "-v", "error", "-f", "lavfi", "-i",
                    "anoisesrc=amplitude=0.05:duration=2:seed=2", "-ar", str(rate), "-ac", str(channels),
                    "-c:a", "libmp3lame", "-b:a", f"{bitrate}k", str(source)], check=True)
    C.apply_lossless_gain(str(source), str(result), steps, tools)
    assert C.no_reencode_detected(str(source), str(result), steps * C.STEP_DB, tools) is True


@pytest.mark.integration
def test_positive_true_peak_and_attenuation(tools, tmp_path):
    source = tmp_path / "transient.mp3"
    subprocess.run([tools["ffmpeg"], "-v", "error", "-f", "lavfi", "-i",
                    "aevalsrc='if(lt(t,0.008),1.25,0.34)*sin(2*PI*1000*t)':s=44100:d=4",
                    "-c:a", "libmp3lame", "-b:a", "192k", str(source)], check=True)
    row = C.process_file(str(source), tools)
    assert float(row["original_tp"]) > 1
    assert row["status"] == "NORMALIZED", row
    assert float(row["resulting_tp"]) > -1  # Attenuation is not a boost.
    assert float(row["actual_mp3_gain_db"]) < 0
    assert abs(float(row["resulting_lufs"]) + 14) < 0.8


def test_boost_planning_accounts_for_exact_step_at_ceiling():
    assert C.choose_gain(-18, -2.5).steps == 0
    assert C.choose_gain(-18, -2.51).steps == 1


def test_cache_rejects_inconclusive_peak(tmp_path):
    source = tmp_path / "source.mp3"
    source.write_bytes(b"source")
    entry = C.make_analysis_cache_entry(str(source), {
        "ok": True, "integrated_lufs": -20, "true_peak_dbtp": float("-inf"),
        "error": None, "probe_info": {"codec": "mp3"},
    })
    assert not C.validate_analysis_cache_document({"version": 1, "entries": {str(source): entry}})


def test_stopping_reaped_tool_never_signals_its_old_group():
    proc = subprocess.Popen([sys.executable, "-c", "pass"])
    proc.communicate(timeout=5)
    with patch.object(C.os, "killpg") as kill:
        C._stop_process(proc)
    kill.assert_not_called()
    assert proc not in C._active_processes


def test_stopping_live_tool_escalates_without_signalling_after_reap():
    proc = Mock(pid=123)
    proc.poll.return_value = None
    proc.wait.side_effect = [subprocess.TimeoutExpired("tool", 0.5), 0]
    with patch.object(C.os, "killpg") as kill:
        C._stop_process(proc)
    assert [call.args for call in kill.call_args_list] == [
        (123, signal.SIGTERM),
        (123, signal.SIGKILL),
    ]


@pytest.mark.parametrize("max_workers", [1, 3])
def test_progress_observer_failure_preserves_completed_results(max_workers):
    def observer(*args):
        raise BrokenPipeError("observer closed")

    def worker(path):
        return {"input_path": path, "status": "NORMAL"}

    rows = C._run_batch(
        [str(i) for i in range(3)], worker, max_workers, observer, on_result=observer,
        on_start=observer,
    )
    assert rows == [{"input_path": str(i), "status": "NORMAL"} for i in range(3)]


@pytest.mark.parametrize("lufs", [-14.0, -13.9, -13.3])
def test_unmeasurable_peak_with_zero_steps_leaves_the_file_alone(tmp_path, lufs):
    source = tmp_path / "source.mp3"
    source.write_bytes(b"fixture")
    analysis = {"ok": True, "integrated_lufs": lufs, "true_peak_dbtp": -math.inf, "probe_info": {}}
    with patch.object(C, "analyze", return_value=analysis):
        preview = C.preview_file(str(source), {})
        result = C.process_file(str(source), {})
    assert preview["status"] == "NORMAL"
    assert result["status"] == "ALREADY_NORMAL"
    assert source.read_bytes() == b"fixture"


def test_cached_planning_reuses_initial_hash_but_keeps_later_revalidation(tmp_path):
    source = tmp_path / "source.mp3"
    source.write_bytes(b"fixture")
    analysis = {
        "ok": True,
        "integrated_lufs": -20,
        "true_peak_dbtp": -10,
        "probe_info": {"codec": "mp3"},
    }
    cache = {str(source.resolve()): C.make_analysis_cache_entry(str(source), analysis)}
    with (
        patch.object(C, "input_fingerprint", wraps=C.input_fingerprint) as fingerprint,
        patch.object(C, "analyze") as analyze,
    ):
        assert C.preview_file(str(source), {}, cache)["status"] == "READY"
    assert fingerprint.call_count == 2
    analyze.assert_not_called()


@pytest.mark.parametrize("steps", [-30, 30])
def test_verification_uses_exact_gain_for_measurement_tolerances(steps):
    probe = {"codec": "mp3", "sample_rate": 44100, "bit_rate": 192000}
    # A measured deviation within tolerance of the exact gain can lie outside
    # tolerance of its nominal 1.5 dB display value at large step counts.
    deviation = math.copysign(0.29, steps)
    delta = steps * C.EXACT_STEP_DB + deviation
    measured = {"ok": True, "integrated_lufs": -60 + delta, "true_peak_dbtp": -60 + delta}
    with (
        patch.object(C, "_probe_all", return_value=probe),
        patch.object(C, "_get_frame_count", return_value=10),
        patch.object(C, "analyze", return_value=measured),
        patch.object(C, "_compare_id3_frames", return_value=(True, [], [])),
        patch.object(C, "no_reencode_detected", return_value=True) as correspondence,
    ):
        ok, checks = C.verify(
            "original",
            "result",
            {"steps": steps, "orig_lufs": -60, "orig_tp": -60},
            {},
            original_probe=probe,
        )
    assert ok, checks
    assert checks["gain_matches"]
    assert checks["true_peak_safe"]
    assert correspondence.call_args.kwargs["sample_rates"] == (44100, 44100)


@pytest.mark.slow
@pytest.mark.parametrize("disconnect", [False, True])
def test_worker_cancellation_protocol_cleans_up_and_emits_no_terminal(tmp_path, disconnect):
    source = tmp_path / "source.mp3"
    source.write_bytes(b"original")
    ready = tmp_path / "tool.pid"
    tool = tmp_path / "gain-tool"
    tool.write_text(
        f"#!{sys.executable}\nimport os,time,pathlib\npathlib.Path({str(ready)!r}).write_text(str(os.getpid()))\ntime.sleep(30)\n"
    )
    tool.chmod(0o755)
    script = f"""
import sys,pathlib,json
sys.path.insert(0, {str(Path(W.__file__).parent)!r})
import lufspot_worker as W
C = W.C
C.find_tools = lambda: {{'env': {{}}, 'mp3rgain': {str(tool)!r}}}
C.analyze = lambda *a, **k: {{'ok': True, 'integrated_lufs': -20, 'true_peak_dbtp': -10, 'probe_info': {{'codec': 'mp3'}}}}
if {disconnect!r}:
    C.preview_paths = lambda *a, **k: k['on_progress'](1, 1, {str(source)!r}, 'processing')
sys.exit(W.main())
"""
    proc = subprocess.Popen(
        [sys.executable, "-c", script],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    import json

    request = {
        "operation": "analyze" if disconnect else "normalize",
        "protocol_version": W.PROTOCOL_VERSION,
        "paths": [str(source)],
    }
    try:
        if disconnect:
            proc.stdout.close()
        proc.stdin.write(json.dumps(request).encode())
        proc.stdin.close()
        proc.stdin = None
        if not disconnect:
            deadline = time.monotonic() + 5
            while not ready.exists() and proc.poll() is None and time.monotonic() < deadline:
                time.sleep(0.01)
            assert ready.exists()
            proc.send_signal(signal.SIGTERM)
        stdout, stderr = proc.communicate(timeout=8)
        assert proc.returncode == -signal.SIGTERM, stderr
        assert b"Traceback" not in stderr
        assert not stdout or not any(
            json.loads(line)["type"] in {"result", "fatal_error"} for line in stdout.splitlines()
        )
        if not disconnect:
            assert [json.loads(line)["type"] for line in stdout.splitlines()] == ["file_start"]
        assert source.read_bytes() == b"original"
        assert not list(tmp_path.rglob("*.lufspot_tmp"))
        if ready.exists():
            with pytest.raises(ProcessLookupError):
                os.kill(int(ready.read_text()), 0)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.communicate()
        if ready.exists():
            try:
                os.kill(int(ready.read_text()), signal.SIGKILL)
            except ProcessLookupError:
                pass
