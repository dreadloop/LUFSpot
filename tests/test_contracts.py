"""Focused regression tests for cross-layer safety contracts."""

from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
import threading
import time
import unicodedata
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import lufspot_core as C
import lufspot_worker as W
import pytest


def test_worker_request_accepts_absolute_unicode_and_flag_like_paths(tmp_path):
    request = W._validate_request({
        "protocol_version": 4,
        "operation": "analyze",
        "paths": [str(tmp_path / "--dry-run.mp3"), str(tmp_path / "canción.mp3")],
        "output_dir": None,
    })
    assert request["paths"][0].endswith("--dry-run.mp3")


@pytest.mark.parametrize("worker_request, message", [
    ({}, "incompatible protocol versions"),
    ({"protocol_version": 1, "operation": "analyze", "paths": ["/a"]}, "incompatible protocol versions"),
    ({"protocol_version": 4, "operation": "other"}, "Unknown worker operation"),
    ({"protocol_version": 4, "operation": "analyze", "paths": []}, "requires at least one"),
    ({"protocol_version": 4, "operation": "analyze", "paths": ["relative.mp3"]}, "absolute"),
    ({"protocol_version": 4, "operation": "check_dependencies", "paths": ["/a"]}, "must not include file paths"),
    ({"protocol_version": 4, "operation": "check_dependencies", "extra": True}, "Unknown worker request field"),
    ({"protocol_version": 4, "operation": "check_dependencies", "target_lufs": -14}, "only for audio"),
])
def test_worker_rejects_invalid_requests(worker_request, message):
    with pytest.raises(W.RequestError, match=message):
        W._validate_request(worker_request)


def test_versioned_cache_rejects_changed_input(tmp_path):
    source = tmp_path / "song.mp3"
    source.write_bytes(b"first")
    analysis = {
        "ok": True,
        "integrated_lufs": -18.0,
        "true_peak_dbtp": -4.0,
        "error": None,
        "probe_info": {"codec": "mp3"},
    }
    entry = C.make_analysis_cache_entry(str(source), analysis)
    cache = {os.path.realpath(source): entry}
    assert C.cached_analysis_for(str(source), cache) == analysis
    source.write_bytes(b"second")
    assert C.cached_analysis_for(str(source), cache) is None


def test_cache_rejects_stat_mismatch_without_hashing(tmp_path):
    source = tmp_path / "song.mp3"
    source.write_bytes(b"first")
    analysis = {
        "ok": True, "integrated_lufs": -18.0, "true_peak_dbtp": -4.0,
        "error": None, "probe_info": {"codec": "mp3"},
    }
    entry = C.make_analysis_cache_entry(str(source), analysis)
    entry["fingerprint"]["size"] += 1
    with patch.object(C, "_sha256", side_effect=AssertionError("must not hash")):
        assert C.cached_analysis_for(str(source), {os.path.realpath(source): entry}) is None


def test_cache_matching_stat_still_requires_sha256(tmp_path):
    source = tmp_path / "song.mp3"
    source.write_bytes(b"first")
    analysis = {
        "ok": True, "integrated_lufs": -18.0, "true_peak_dbtp": -4.0,
        "error": None, "probe_info": {"codec": "mp3"},
    }
    entry = C.make_analysis_cache_entry(str(source), analysis)
    with patch.object(C, "_sha256", return_value="0" * 64) as digest:
        assert C.cached_analysis_for(str(source), {os.path.realpath(source): entry}) is None
    digest.assert_called_once_with(os.path.realpath(source))


@pytest.mark.parametrize("lufs,tp", [
    (float("nan"), -4.0), (float("inf"), -4.0), (-18.0, float("nan")),
    (-18.0, float("inf")),
])
def test_choose_gain_rejects_inconclusive_numbers(lufs, tp):
    with pytest.raises(ValueError):
        C.choose_gain(lufs, tp)


def test_invalid_analysis_becomes_failed_row(tmp_path):
    source = tmp_path / "song.mp3"
    source.write_bytes(b"audio")
    analysis = {
        "ok": True, "integrated_lufs": -18.0, "true_peak_dbtp": float("nan"),
        "error": None, "probe_info": {"codec": "mp3"},
    }
    with (
        patch.object(C, "analyze", return_value=analysis),
    ):
        row = C.preview_file(str(source), str(tmp_path / "out.mp3"), {})
    assert row["status"] == "FAILED"
    assert "Invalid audio measurement" in row["warnings"]


def test_cache_schema_validation():
    assert not C.validate_analysis_cache_document({})
    assert not C.validate_analysis_cache_document(
        {"version": C.ANALYSIS_CACHE_VERSION, "entries": {"x": {}}}
    )


def test_collection_excludes_existing_output_and_temp_files(tmp_path):
    library = tmp_path / "Library"
    output = tmp_path / C.OUTPUT_FOLDER_NAME
    library.mkdir()
    output.mkdir()
    (library / "song.mp3").write_bytes(b"audio")
    (library / "stale.lufspot_verify_tmp").write_bytes(b"temp")
    (output / "old.mp3").write_bytes(b"old output")
    items, output_root = C._collect_items([str(library)])
    assert output_root == str(output)
    assert [Path(path).name for path, _ in items] == ["song.mp3"]


def test_collection_deduplicates_overlapping_and_symlinked_inputs(tmp_path):
    library = tmp_path / "Library"
    library.mkdir()
    song = library / "song.mp3"
    song.write_bytes(b"audio")
    alias = tmp_path / "alias.mp3"
    alias.symlink_to(song)

    items, _ = C._collect_items([str(library), str(song), str(alias)])
    assert [os.path.realpath(path) for path, _ in items] == [os.path.realpath(song)]


@pytest.mark.skipif(sys.platform != "darwin", reason="macOS filesystem spelling contract")
def test_collection_deduplicates_unicode_and_case_spellings_of_same_file(tmp_path):
    decomposed = unicodedata.normalize("NFD", "café.mp3")
    source = tmp_path / decomposed
    source.write_bytes(b"audio")
    alternate_unicode = tmp_path / unicodedata.normalize("NFC", "café.mp3")
    alternate_case = tmp_path / decomposed.upper()
    if not alternate_unicode.exists() or not alternate_case.exists():
        pytest.skip("test volume is case- or normalization-sensitive")
    items, _ = C._collect_items([str(source), str(alternate_unicode), str(alternate_case)])
    assert len(items) == 1


def test_collection_keeps_distinct_files_with_distinct_identities(tmp_path):
    first = tmp_path / "first.mp3"
    second = tmp_path / "second.mp3"
    first.write_bytes(b"same bytes")
    second.write_bytes(b"same bytes")
    items, _ = C._collect_items([str(first), str(second)])
    assert [Path(path).name for path, _ in items] == ["first.mp3", "second.mp3"]


def test_duration_timeout_policy():
    assert C._duration_timeout(None) == 300
    assert C._duration_timeout(float("nan")) == 300
    assert C._duration_timeout(30) == 300
    assert C._duration_timeout(200) == 400
    assert C._max_audio_duration(None, float("nan"), -1) is None
    assert C._max_audio_duration(30, 31.5) == 31.5


def test_no_reencode_rejects_unequal_decoded_lengths():
    tools = {"env": {}}
    with (
        patch.object(C, "_get_sample_rate", return_value=44100),
        patch.object(C, "_decode_raw_stream", side_effect=[iter([b"\0" * 8]), iter([b"\0" * 4])]),
    ):
        assert C.no_reencode_detected("a", "b", 0.0, tools) is False


def _fake_decoder(tmp_path, body):
    script = tmp_path / "fake_ffmpeg.py"
    script.write_text("#!/usr/bin/env python3\n" + body)
    script.chmod(0o755)
    return str(script)


def test_decode_drains_large_stderr_without_deadlock(tmp_path):
    decoder = _fake_decoder(
        tmp_path,
        "import os\n"
        "os.write(2, b'x' * 200000)\n"
        "os.write(1, b'\\0' * 16)\n",
    )
    with pytest.raises(C.ToolError, match="decode failed"):
        list(C._decode_raw_stream("ignored.mp3", {"ffmpeg": decoder, "env": {}}))


def test_decode_nonzero_exit_preserves_bounded_diagnostic(tmp_path):
    decoder = _fake_decoder(
        tmp_path,
        "import os, sys\n"
        "os.write(2, b'useful diagnostic' + b'x' * 200000)\n"
        "sys.exit(7)\n",
    )
    with pytest.raises(C.ToolError, match="useful diagnostic") as error:
        list(C._decode_raw_stream("ignored.mp3", {"ffmpeg": decoder, "env": {}}))
    assert len(str(error.value)) <= C.ERROR_SNIPPET_LEN + len("decode failed: ")


def test_tool_failures_omit_memory_addresses_and_full_paths(tmp_path):
    source = tmp_path / "Private Folder" / "12 Mislabeled.mp3"
    stderr = (
        f"[mp3 @ 0x600001c94000] Failed to find two consecutive MPEG audio frames.\n"
        f"{source}: Invalid data found when processing input\n"
        f"{source}: Invalid data found when processing input\n"
    ).encode()
    proc = subprocess.CompletedProcess(["/opt/tools/ffprobe", "-i", str(source)], 1, b"", stderr)
    with pytest.raises(C.ToolError) as error:
        C._require_success(proc, "Audio probe")
    assert str(error.value) == (
        "Audio probe failed (exit code 1): Failed to find two consecutive MPEG audio frames.\n"
        "12 Mislabeled.mp3: Invalid data found when processing input"
    )


def test_decode_timeout_terminates_child(tmp_path):
    decoder = _fake_decoder(tmp_path, "import time\ntime.sleep(30)\n")
    tools = {"ffmpeg": decoder, "env": {}}
    processes = []
    start_process = C._start_process

    def capture_process(*args, **kwargs):
        # The timeout can expire before the child's Python code starts.
        # Capture the real process in the parent instead of waiting for a PID file.
        proc = start_process(*args, **kwargs)
        processes.append(proc)
        return proc

    try:
        with (
            patch.object(C, "_start_process", side_effect=capture_process),
            patch.object(C, "_duration_timeout", return_value=1),
        ):
            with pytest.raises(C.ToolError, match="timed out after 1 seconds"):
                list(C._decode_raw_stream("ignored.mp3", tools))
        assert len(processes) == 1
        proc = processes[0]
        assert proc.returncode is not None
        assert proc not in C._active_processes
        with pytest.raises(ProcessLookupError):
            os.kill(proc.pid, 0)
    finally:
        for proc in processes:
            C._stop_process(proc)


def test_closing_decode_generator_terminates_child(tmp_path):
    pid_path = tmp_path / "pid"
    decoder = _fake_decoder(
        tmp_path,
        "import os, time\n"
        "open(os.environ['FAKE_PID_PATH'], 'w').write(str(os.getpid()))\n"
        "while True:\n"
        " os.write(1, b'\\0' * 262144)\n"
        " time.sleep(0.01)\n",
    )
    stream = C._decode_raw_stream(
        "ignored.mp3", {"ffmpeg": decoder, "env": {"FAKE_PID_PATH": str(pid_path)}}
    )
    assert len(next(stream)) == C.REENCODE_CHUNK_SAMPLES * 4
    stream.close()
    pid = int(pid_path.read_text())
    with pytest.raises(ProcessLookupError):
        os.kill(pid, 0)


def test_verify_verdict_includes_every_structural_check():
    original_probe = {
        "codec": "mp3", "sample_rate": 44100, "bit_rate": 192000,
        "tags": {}, "has_artwork": False,
    }
    result_probe = dict(original_probe, sample_rate=48000)
    analyzed = {
        "ok": True, "integrated_lufs": -14.0, "true_peak_dbtp": -2.0,
        "probe_info": result_probe,
    }
    with (
        patch.object(C, "_probe_all", return_value=result_probe),
        patch.object(C, "_get_frame_count", return_value=10),
        patch.object(C, "analyze", return_value=analyzed),
        patch.object(C, "_compare_id3_frames", return_value=(True, [], [])),
        patch.object(C, "no_reencode_detected", return_value=True),
    ):
        ok, checks = C.verify(
            "original.mp3", "result.mp3", {"steps": 0, "orig_lufs": -14.0},
            {}, original_probe=original_probe,
        )
    assert checks["sample_rate_same"] is False
    assert ok is False


def test_failed_verification_never_publishes_candidate(tmp_path):
    source = tmp_path / "source.mp3"
    destination = tmp_path / "out" / "source.mp3"
    source.write_bytes(b"source")
    analysis = {
        "ok": True, "integrated_lufs": -20.0, "true_peak_dbtp": -10.0,
        "error": None, "probe_info": {"codec": "mp3"},
    }

    def fake_apply(src, dst, steps, tools):
        Path(dst).parent.mkdir(parents=True, exist_ok=True)
        Path(dst).write_bytes(b"candidate")
        return True

    with (
        patch.object(C, "analyze", return_value=analysis),
        patch.object(C, "apply_lossless_gain", side_effect=fake_apply),
        patch.object(C, "verify", return_value=(False, {"codec_mp3": False, "resulting_lufs": None, "resulting_tp": None})),
    ):
        row = C.process_file(str(source), str(destination), {})
    assert row["status"] == "FAILED"
    assert not destination.exists()
    assert not list(destination.parent.glob("*.lufspot_verify_tmp"))


def test_publish_failure_preserves_existing_output_and_removes_candidate(tmp_path):
    source = tmp_path / "source.mp3"
    destination = tmp_path / "out" / "source.mp3"
    source.write_bytes(b"source")
    destination.parent.mkdir()
    destination.write_bytes(b"published")
    analysis = {
        "ok": True, "integrated_lufs": -20.0, "true_peak_dbtp": -10.0,
        "error": None, "probe_info": {"codec": "mp3"},
    }

    def fake_apply(src, dst, steps, tools):
        Path(dst).write_bytes(b"verified candidate")
        return True

    checks = {"resulting_lufs": -14.0, "resulting_tp": -4.0}
    with (
        patch.object(C, "analyze", return_value=analysis),
        patch.object(C, "apply_lossless_gain", side_effect=fake_apply),
        patch.object(C, "verify", return_value=(True, checks)),
        patch.object(C, "_publish_exclusive", side_effect=OSError("disk full")),
    ):
        row = C.process_file(str(source), str(destination), {})

    assert row["status"] == "FAILED"
    assert "Could not save the verified output" in row["warnings"]
    assert destination.read_bytes() == b"published"
    assert source.read_bytes() == b"source"
    assert not list(destination.parent.glob("*.lufspot_verify_tmp"))


def test_mp3rgain_failure_removes_temporary_output(tmp_path):
    source = tmp_path / "source.mp3"
    destination = tmp_path / "out" / "source.mp3"
    source.write_bytes(b"source")
    failed = SimpleNamespace(returncode=1, stderr=b"gain failed")

    with patch.object(C, "_run", return_value=failed):
        with pytest.raises(C.ToolError, match="mp3rgain failed"):
            C.apply_lossless_gain(
                str(source), str(destination), 1,
                {"mp3rgain": "mp3rgain", "env": {}},
            )

    assert source.read_bytes() == b"source"
    assert not destination.exists()
    assert not list(destination.parent.glob("*.lufspot_tmp"))


def test_batch_keeps_streamed_results_before_cancellation():
    streamed = []

    def worker(src, dst, tools, analysis_cache=None, target_lufs=C.TARGET_LUFS):
        if src.endswith("second.mp3"):
            raise KeyboardInterrupt
        row = C._blank_row(src, dst)
        row["status"] = "NORMAL"
        return row

    with pytest.raises(KeyboardInterrupt):
        C._run_batch(
            [("first.mp3", "out/first.mp3"), ("second.mp3", "out/second.mp3")],
            {}, worker, 1, None, on_result=lambda row, current, total: streamed.append(row),
        )
    assert [row["input_path"] for row in streamed] == ["first.mp3"]


def test_summary_counts_results():
    rows = [
        {**C._blank_row("a,track.mp3", "out/a.mp3"), "status": "NORMALIZED"},
        {**C._blank_row("b.mp3", ""), "status": "FAILED", "warnings": "bad, input"},
    ]
    counts, summary = C.summarize(rows)
    assert counts["NORMALIZED"] == 1
    assert counts["FAILED"] == 1
    assert counts["warnings"] == 0
    assert summary == "2 files processed — 1 normalized — 1 failed"


def test_sigterm_during_gain_removes_inflight_temp_and_preserves_published_output(tmp_path):
    source = tmp_path / "source.mp3"
    destination = tmp_path / "out" / "candidate.mp3"
    published = tmp_path / "out" / "published.mp3"
    ready = tmp_path / "gain-ready"
    gain_pid = tmp_path / "gain-pid"
    fake_gain = tmp_path / "fake-mp3rgain"
    source.write_bytes(b"source")
    published.parent.mkdir()
    published.write_bytes(b"published")
    fake_gain.write_text(
        "#!/bin/sh\n"
        "echo $$ > \"$LUFSPOT_TEST_GAIN_PID\"\n"
        ": > \"$LUFSPOT_TEST_READY\"\n"
        "sleep 30\n"
    )
    fake_gain.chmod(0o755)

    script = """
import os
import lufspot_core as C
C.install_signal_handlers()
C.apply_lossless_gain(
    os.environ["LUFSPOT_TEST_SOURCE"],
    os.environ["LUFSPOT_TEST_DESTINATION"],
    1,
    {"mp3rgain": os.environ["LUFSPOT_TEST_GAIN"], "env": dict(os.environ)},
)
"""
    env = dict(os.environ)
    env.update({
        "PYTHONPATH": str(Path(C.__file__).parent),
        "LUFSPOT_TEST_SOURCE": str(source),
        "LUFSPOT_TEST_DESTINATION": str(destination),
        "LUFSPOT_TEST_GAIN": str(fake_gain),
        "LUFSPOT_TEST_GAIN_PID": str(gain_pid),
        "LUFSPOT_TEST_READY": str(ready),
    })
    proc = subprocess.Popen([sys.executable, "-c", script], env=env)
    deadline = time.monotonic() + 10
    while not ready.exists() and proc.poll() is None and time.monotonic() < deadline:
        time.sleep(0.02)
    assert ready.exists(), "controlled mp3rgain substitute never started"
    proc.send_signal(signal.SIGTERM)
    try:
        assert proc.wait(timeout=10) == -signal.SIGTERM
        assert source.read_bytes() == b"source"
        assert published.read_bytes() == b"published"
        assert not destination.exists()
        assert not list(destination.parent.glob("*.lufspot_tmp"))
    finally:
        if gain_pid.exists():
            try:
                os.kill(int(gain_pid.read_text()), signal.SIGTERM)
            except (ProcessLookupError, ValueError):
                pass


def test_worker_rejects_command_line_use_and_malformed_stdin():
    proc = subprocess.run(
        [sys.executable, str(Path(W.__file__)), "--help"],
        input="not-json", capture_output=True, text=True, check=False,
    )
    assert proc.returncode == 1
    event = json.loads(proc.stdout)
    assert event["type"] == "fatal_error"
    assert event["protocol_version"] == 4
    assert "Usage:" not in proc.stdout


def test_dependency_check_success_is_structured(capsys):
    with (
        patch.object(W.C, "install_signal_handlers"),
        patch.object(W.C, "find_tools", return_value={}),
    ):
        assert W.run({"protocol_version": 4, "operation": "check_dependencies"}) == 0
    captured = capsys.readouterr()
    assert captured.err == ""
    event = json.loads(captured.out)
    assert event == {
        "protocol_version": 4, "operation": "check_dependencies", "type": "result", "ok": True
    }


def test_dependency_check_failure_is_one_structured_error(capsys):
    with (
        patch.object(W, "_read_request", return_value={"protocol_version": 4, "operation": "check_dependencies"}),
        patch.object(W.C, "install_signal_handlers"),
        patch.object(W.C, "find_tools", side_effect=C.ToolError("ffmpeg missing")),
    ):
        assert W.main() == 1
    captured = capsys.readouterr()
    assert captured.err == ""
    event = json.loads(captured.out)
    assert event["type"] == "fatal_error"
    assert event["error"] == "ffmpeg missing"


def test_worker_analyze_streams_ordered_events_and_terminal_result(tmp_path, capsys):
    source = str(tmp_path / "song.mp3")
    cache_entry = {
        "fingerprint": {
            "canonical_path": source, "size": 1, "mtime_ns": 1, "sha256": "a" * 64,
        },
        "analysis": {
            "ok": True, "integrated_lufs": -18.0, "true_peak_dbtp": -4.0,
            "error": None, "probe_info": {"codec": "mp3"},
        },
    }
    row = {
        **C._blank_row(source, str(tmp_path / "out.mp3")),
        "status": "READY",
        "_analysis_cache_entry": cache_entry,
    }

    def preview(paths, tools, on_progress, on_result, output_root, **kwargs):
        on_progress(1, 1, paths[0], "processing")
        on_result(row, 1, 1)
        return [row], str(tmp_path / "out")

    with (
        patch.object(W.C, "install_signal_handlers"),
        patch.object(W.C, "find_tools", return_value={}),
        patch.object(W.C, "preview_paths", side_effect=preview),
    ):
        code = W.run({"protocol_version": 4, "operation": "analyze", "paths": [source]})

    events = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert code == 0
    assert [event["type"] for event in events] == ["progress", "file_done", "result"]
    assert all(event["protocol_version"] == 4 and event["operation"] == "analyze" for event in events)
    assert events[1]["analysis_cache_entry"] == cache_entry
    assert "files" not in events[-1]
    assert "analysis_cache" not in events[-1]


@pytest.mark.parametrize("operation", ["analyze", "normalize"])
def test_worker_reports_each_start_before_its_result(tmp_path, capsys, operation):
    paths = [str(tmp_path / f"{index}.mp3") for index in range(6)]
    for path in paths:
        Path(path).write_bytes(b"fixture")
    first_four = threading.Barrier(4, timeout=5)

    def work(src, dst, tools, **kwargs):
        if src in paths[:4]:
            first_four.wait()  # Passes only while four tracks run at once.
        if src == paths[1]:
            raise RuntimeError("fixture failure")
        return {**C._blank_row(src, ""), "status": "NORMAL" if operation == "analyze" else "ALREADY_NORMAL"}

    with (
        patch.object(W.C, "install_signal_handlers"),
        patch.object(W.C, "find_tools", return_value={}),
        patch.object(C.os, "cpu_count", return_value=8),
        patch.object(W.C, "preview_file" if operation == "analyze" else "process_file", side_effect=work),
    ):
        assert W.run({"protocol_version": 4, "operation": operation, "paths": paths}) == 2

    events = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert [event["type"] for event in events[:4]] == ["file_start"] * 4
    assert {event["path"] for event in events[:4]} == set(paths[:4])
    assert all("current" not in event for event in events if event["type"] == "file_start")
    active, finished = set(), []
    for index, event in enumerate(events[:-1]):
        if event["type"] == "file_start":
            assert event["path"] not in active and event["path"] not in finished
            active.add(event["path"])
            assert len(active) <= 4
        elif event["type"] == "progress":
            assert events[index + 1]["type"] == "file_done"
            assert events[index + 1]["row"]["input_path"] == event["path"]
        else:
            active.remove(event["row"]["input_path"])
            finished.append(event["row"]["input_path"])
            assert event["current"] == len(finished)
    assert not active and sorted(finished) == paths
    assert events[-1]["type"] == "result"
    failed = [event["row"] for event in events if event["type"] == "file_done" and event["row"]["status"] == "FAILED"]
    assert [row["input_path"] for row in failed] == [paths[1]]


@pytest.mark.parametrize("max_workers", [1, 4])
def test_cancel_starts_no_waiting_track(max_workers):
    started = []
    results = []

    def work(src, dst, tools, **kwargs):
        C._cancelled.set()
        C._check_cancelled()

    try:
        with pytest.raises(C.CancelledError):
            C._run_batch(
                [(str(index), "out") for index in range(12)], {}, work, max_workers, None,
                on_result=lambda *args: results.append(args), on_start=started.append,
            )
    finally:
        C._cancelled.clear()
    assert 1 <= len(started) <= max_workers
    assert not results


def test_worker_normalize_returns_result_and_exit_two_for_file_failure(tmp_path, capsys):
    source = str(tmp_path / "song.mp3")
    output = tmp_path / "out"
    row = {**C._blank_row(source, ""), "status": "FAILED", "warnings": "bad input"}

    with (
        patch.object(W.C, "install_signal_handlers"),
        patch.object(W.C, "find_tools", return_value={}),
        patch.object(W.C, "process_paths", return_value=([row], str(output))),
    ):
        code = W.run({"protocol_version": 4, "operation": "normalize", "paths": [source]})

    event = json.loads(capsys.readouterr().out)
    assert code == 2
    assert event["type"] == "result"
    assert event["counts"]["FAILED"] == 1
    assert "files" not in event
    assert event["output_path"] is None
    assert not output.exists()


def test_core_import_does_not_replace_signal_handlers():
    script = """
import signal
before = signal.getsignal(signal.SIGINT)
import lufspot_core
assert signal.getsignal(signal.SIGINT) is before
"""
    env = dict(os.environ, PYTHONPATH=str(Path(C.__file__).parent))
    proc = subprocess.run(
        [sys.executable, "-c", script], capture_output=True, text=True,
        check=False, env=env,
    )
    assert proc.returncode == 0, proc.stderr


def test_install_signal_handlers_is_explicit():
    with patch.object(signal, "signal") as install:
        C.install_signal_handlers()
    installed = {call.args[0]: call.args[1] for call in install.call_args_list}
    assert installed[signal.SIGINT] is C.cleanup_inflight_tmps
    assert installed[signal.SIGTERM] is C.cleanup_inflight_tmps


def test_appkit_source_contracts_use_current_status_vocabulary():
    source = (Path(__file__).parents[1] / "app" / "main.m").read_text()
    for status in (
        "READY", "CAP_READY", "CAP_NORMAL", "NORMAL", "NORMALIZED",
        "CAP_NORMALIZED", "ALREADY_CAP_NORMAL", "ALREADY_NORMAL",
        "SKIPPED_NOT_MP3", "SKIPPED_NOT_FOUND", "FAILED",
    ):
        assert f'@"{status}"' in source
    assert "LIMITED_INC" not in source
    assert "LIMITED_DONE" not in source
    assert 'e.status = @"SKIPPED"' not in source
    assert "click Dry Run" not in source
    assert "Dry run complete" not in source
    assert "LUFSpotStatusLabel" in source
    assert "batchStatusCounts" in source
    assert "LUFSpotStatusOrder" in source


def test_appkit_source_contracts_retain_diagnostics_and_results():
    source = (Path(__file__).parents[1] / "app" / "main.m").read_text()
    assert "toolTipForCell" in source
    for field in ("reason", "warnings", "resultingLufs", "resultingTruePeak"):
        assert field in source
    assert "Reveal Last Output" in source


def test_appkit_filters_canonical_duplicates_and_output_tree_before_listing():
    source = (Path(__file__).parents[1] / "app" / "main.m").read_text()
    assert "canonicalInputPath:" in source
    assert "stringByResolvingSymlinksInPath" in source
    assert "insideOutputRoot:" in source
    assert "seenPaths" in source
    assert "skipDescendants" in source


def test_appkit_requires_supported_python_and_safe_quit_default():
    source = (Path(__file__).parents[1] / "app" / "main.m").read_text()
    assert "sys.version_info >= (3, 10)" in source
    keep = source.index('[alert addButtonWithTitle:@"Keep Working"]')
    cancel = source.index('[alert addButtonWithTitle:@"Cancel Run and Quit"]')
    assert keep < cancel


def test_build_and_ci_enable_warning_hygiene_and_bundle_project_version():
    root = Path(__file__).parents[1]
    build = (root / "app" / "build_app.sh").read_text()
    ci = (root / ".github" / "workflows" / "ci.yml").read_text()
    for flag in ("-Wall", "-Wextra", "-Werror", "-O2"):
        assert flag in build
    assert "-Wall -Wextra -Werror app/main.m" in ci
    assert "lufspot_worker.py" in build
    assert "lufspot_cli.py" not in build
    assert "_lufspot_version.py" not in build
    assert 'plutil -replace CFBundleVersion -string "$VERSION"' in build
    assert 'plutil -replace CFBundleShortVersionString -string "$VERSION"' in build
    assert '"$SCRIPT_DIR/AppIcon.icon"' in build
    assert "CFBundleIconName" in build
    assert 'test -s "$CONTENTS/Resources/Assets.car"' in build
    assert "xcrun actool --compile" in build
    assert 'codesign --verify --deep --strict "$APP"' in build


def test_setup_and_development_tooling_contracts():
    root = Path(__file__).parents[1]
    setup = (root / "setup.sh").read_text()
    project = (root / "pyproject.toml").read_text()
    makefile = (root / "Makefile").read_text()
    assert "sys.version_info >= (3, 10)" in setup
    assert "librsvg" not in setup
    assert "head -1" not in setup
    assert "[tool.hypothesis]" not in project
    assert 'source_paths = ["backend/lufspot_core.py"]' in project
    assert '"mutmut>=3.7,<4"' in project
    assert "pip install -e '.[dev]'" in makefile
    assert not (root / "requirements-dev.txt").exists()


def test_appkit_uses_private_worker_protocol_without_temp_cache_bridge():
    root = Path(__file__).parents[1]
    source = (root / "app" / "main.m").read_text()
    assert "lufspot_worker.py" in source
    assert "lufspot_cli.py" not in source
    assert "launchWorkerWithRequest" in source
    assert "standardInput = inputPipe" in source
    assert '@"protocol_version"' in source
    assert '@"fatal_error"' in source
    assert "LUFSpotWorkerProtocolVersion = 4" in source
    assert '@"analysis_cache_entry"' in source
    assert "analysisCachePath" not in source
    for removed_flag in ("--dry-run", "--progress", "--cache-json", "--output-dir", "--no-notify"):
        assert removed_flag not in source


def test_appkit_quit_and_nonblocking_finalizer_contracts():
    source = (Path(__file__).parents[1] / "app" / "main.m").read_text()
    quit_handler = source.split("- (NSApplicationTerminateReply)applicationShouldTerminate:", 1)[1].split("#pragma mark", 1)[0]
    finalizer = source.split("- (void)taskDidTerminate:", 1)[1].split("- (void)restorePublishedOutputAccess", 1)[0]
    assert "return NSTerminateLater;" in quit_handler
    assert "self.terminationPending = YES;" in quit_handler
    assert "replyToApplicationShouldTerminate:YES" in finalizer
    assert "readDataToEndOfFile" not in finalizer


@pytest.mark.integration
def test_worker_normalizes_only_requested_subset(
    tools, temp_dir, generate_mp3,
):
    library = temp_dir / "Library"
    album = library / "Artist" / "Album"
    album.mkdir(parents=True)
    paths = [
        str(generate_mp3(f"Library/Artist/Album/{name}.mp3", src_filter="volume=2", duration=1))
        for name in ("first", "untouched", "last")
    ]
    originals = {path: Path(path).read_bytes() for path in paths}
    output = temp_dir / "output"

    def request_worker(request):
        result = subprocess.run(
            [sys.executable, str(Path(W.__file__))], input=json.dumps(request),
            capture_output=True, text=True, env=tools["env"], timeout=60,
        )
        assert result.returncode == 0, result.stdout + result.stderr
        events = [json.loads(line) for line in result.stdout.splitlines()]
        assert events[-1]["type"] == "result"
        assert sum(event["type"] in {"result", "fatal_error"} for event in events) == 1
        return events

    selected = [paths[0], paths[2]]
    preview = request_worker({
        "protocol_version": 4, "operation": "analyze", "paths": selected,
        "content_roots": {path: str(library) for path in selected},
        "output_dir": str(output), "target_lufs": -18.5,
    })
    analyses = {event["row"]["input_path"]: event for event in preview if event["type"] == "file_done"}
    assert all(event["row"]["status"] in {"READY", "CAP_READY"} for event in analyses.values())
    assert set(analyses) == set(selected)
    assert all(event["total"] == 2 for event in preview if event["type"] in {"progress", "file_done"})
    assert not list(output.rglob("*.mp3"))
    assert all(Path(path).read_bytes() == original for path, original in originals.items())
    events = request_worker({
        "protocol_version": 4, "operation": "normalize", "paths": selected,
        "content_roots": {path: str(library) for path in selected},
        "analysis_cache": {"version": 1, "entries": {
            path: analyses[path]["analysis_cache_entry"] for path in selected
        }},
        "output_dir": str(output), "target_lufs": -18.5,
    })
    published_root = Path(events[-1]["output_path"])
    assert published_root == output / C.OUTPUT_FOLDER_NAME
    done = [event for event in events if event["type"] == "file_done"]
    assert {event["row"]["input_path"] for event in done} == set(selected)
    assert all(event["total"] == 2 for event in events if event["type"] in {"progress", "file_done"})
    for event in done:
        row = event["row"]
        assert row["status"] in {"NORMALIZED", "CAP_NORMALIZED"}
        assert float(row["target_lufs"]) == -18.5
        assert Path(row["output_path"]) == published_root / "Artist" / "Album" / Path(row["input_path"]).name
        assert Path(row["output_path"]).is_file()
    assert not (published_root / "Artist" / "Album" / "untouched.mp3").exists()
    assert len(list(output.rglob("*.mp3"))) == 2
    assert {path.suffix for path in output.rglob("*") if path.is_file()} == {".mp3"}
    assert all(Path(path).read_bytes() == original for path, original in originals.items())
    assert not list(output.rglob("*.lufspot*_tmp"))


@pytest.mark.integration
@pytest.mark.parametrize("operation", ["analyze", "normalize"])
@pytest.mark.parametrize("collection", ["excluded_only", "mixed", "duplicate_identity"])
def test_worker_collection_omissions_keep_real_results(
    tools, temp_dir, generate_mp3, operation, collection,
):
    output = temp_dir / "chosen-output"
    (temp_dir / "Library").mkdir()
    (output / C.OUTPUT_FOLDER_NAME).mkdir(parents=True)
    outside = generate_mp3("Library/outside.mp3", src_filter="volume=2", duration=1)
    inside = generate_mp3(
        f"chosen-output/{C.OUTPUT_FOLDER_NAME}/inside.mp3", src_filter="volume=2", duration=1,
    )
    if collection == "duplicate_identity":
        alias = outside.with_name("alias.mp3")
        os.link(outside, alias)
        paths = [outside, alias]
    else:
        paths = [inside] if collection == "excluded_only" else [outside, inside]
    originals = {path: path.read_bytes() for path in paths}
    request = {
        "protocol_version": 4, "operation": operation, "paths": [str(path) for path in paths],
        "output_dir": str(output), "target_lufs": -18.5,
        "content_roots": {str(path): str(path.parent) for path in paths},
    }
    result = subprocess.run(
        [sys.executable, str(Path(W.__file__))], input=json.dumps(request),
        capture_output=True, text=True, env=tools["env"], timeout=60,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert events[-1]["type"] == "result"
    done = [event for event in events if event["type"] == "file_done"]
    expected = [] if collection == "excluded_only" else [str(outside)]
    assert [event["row"]["input_path"] for event in done] == expected
    assert len(done) < len(paths)  # The app must accept this valid collector shortfall.
    published_nothing = operation == "normalize" and not expected
    assert events[-1]["output_path"] == (
        None if published_nothing else str(output / C.OUTPUT_FOLDER_NAME))
    if operation == "normalize":
        for event in done:
            assert event["row"]["status"] in {"NORMALIZED", "CAP_NORMALIZED"}
            assert Path(event["row"]["output_path"]).is_file()
    assert all(path.read_bytes() == original for path, original in originals.items())
