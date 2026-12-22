"""Focused regression tests for cross-layer safety contracts."""

from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
import threading
import unicodedata
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import lufspot_core as C
import lufspot_worker as W
import pytest


def test_worker_request_accepts_absolute_unicode_and_flag_like_paths(tmp_path):
    request = W._validate_request({
        "protocol_version": 5,
        "operation": "analyze",
        "paths": [str(tmp_path / "--dry-run.mp3"), str(tmp_path / "canción.mp3")],
    })
    assert request["paths"][0].endswith("--dry-run.mp3")


@pytest.mark.parametrize("worker_request, message", [
    ({}, "incompatible protocol versions"),
    ({"protocol_version": 1, "operation": "analyze", "paths": ["/a"]}, "incompatible protocol versions"),
    ({"protocol_version": 5, "operation": "other"}, "Unknown worker operation"),
    ({"protocol_version": 5, "operation": "analyze", "paths": []}, "requires at least one"),
    ({"protocol_version": 5, "operation": "analyze", "paths": ["relative.mp3"]}, "absolute"),
    ({"protocol_version": 5, "operation": "check_dependencies", "paths": ["/a"]}, "must not include file paths"),
    ({"protocol_version": 5, "operation": "check_dependencies", "extra": True}, "Unknown worker request field"),
    ({"protocol_version": 5, "operation": "check_dependencies", "target_lufs": -14}, "only for analyze and normalize"),
    ({"protocol_version": 5, "operation": "restore", "paths": ["/a"], "target_lufs": -14}, "only for analyze and normalize"),
    ({"protocol_version": 5, "operation": "restore", "paths": []}, "requires at least one"),
    ({"protocol_version": 5, "operation": "normalize", "paths": ["/a"], "output_dir": "/out"}, "Unknown worker request field"),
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
        row = C.preview_file(str(source), {})
    assert row["status"] == "FAILED"
    assert "Invalid audio measurement" in row["warnings"]


def test_cache_schema_validation():
    assert not C.validate_analysis_cache_document({})
    assert not C.validate_analysis_cache_document(
        {"version": C.ANALYSIS_CACHE_VERSION, "entries": {"x": {}}}
    )


def test_collection_deduplicates_overlapping_and_symlinked_inputs(tmp_path):
    library = tmp_path / "Library"
    library.mkdir()
    song = library / "song.mp3"
    song.write_bytes(b"audio")
    alias = tmp_path / "alias.mp3"
    alias.symlink_to(song)

    items = C._collect_items([str(library), str(song), str(alias)])
    assert [os.path.realpath(path) for path in items] == [os.path.realpath(song)]


@pytest.mark.skipif(sys.platform != "darwin", reason="macOS filesystem spelling contract")
def test_collection_deduplicates_unicode_and_case_spellings_of_same_file(tmp_path):
    decomposed = unicodedata.normalize("NFD", "café.mp3")
    source = tmp_path / decomposed
    source.write_bytes(b"audio")
    alternate_unicode = tmp_path / unicodedata.normalize("NFC", "café.mp3")
    alternate_case = tmp_path / decomposed.upper()
    if not alternate_unicode.exists() or not alternate_case.exists():
        pytest.skip("test volume is case- or normalization-sensitive")
    items = C._collect_items([str(source), str(alternate_unicode), str(alternate_case)])
    assert len(items) == 1


def test_collection_keeps_distinct_files_with_distinct_identities(tmp_path):
    first = tmp_path / "first.mp3"
    second = tmp_path / "second.mp3"
    first.write_bytes(b"same bytes")
    second.write_bytes(b"same bytes")
    items = C._collect_items([str(first), str(second)])
    assert [Path(path).name for path in items] == ["first.mp3", "second.mp3"]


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


def test_mp3rgain_failure_keeps_the_input_and_removes_the_candidate(tmp_path):
    source = tmp_path / "source.mp3"
    source.write_bytes(b"source")
    analysis = {
        "ok": True, "integrated_lufs": -20.0, "true_peak_dbtp": -10.0,
        "error": None, "probe_info": {"codec": "mp3"},
    }
    failed = SimpleNamespace(returncode=1, stderr=b"gain failed")
    with patch.object(C, "analyze", return_value=analysis), patch.object(C, "_run", return_value=failed):
        row = C.process_file(str(source), {"mp3rgain": "mp3rgain", "env": {}})
    assert row["status"] == "FAILED"
    assert "mp3rgain failed: gain failed" in row["warnings"]
    assert source.read_bytes() == b"source"
    assert [path.name for path in tmp_path.iterdir()] == ["source.mp3"]


def test_batch_keeps_streamed_results_before_cancellation():
    streamed = []

    def worker(path):
        if path == "second.mp3":
            raise KeyboardInterrupt
        return {**C._blank_row(path), "status": "NORMAL"}

    with pytest.raises(KeyboardInterrupt):
        C._run_batch(["first.mp3", "second.mp3"], worker, 1,
                     on_result=lambda row, current, total: streamed.append(row))
    assert [row["input_path"] for row in streamed] == ["first.mp3"]


def test_summary_counts_results():
    rows = [
        {**C._blank_row("a.mp3"), "status": "NORMALIZED"},
        {**C._blank_row("b.mp3"), "status": "FAILED", "warnings": "bad input"},
    ]
    counts, summary = C.summarize(rows)
    assert counts["NORMALIZED"] == 1
    assert counts["FAILED"] == 1
    assert counts["warnings"] == 0
    assert summary == "2 files processed — 1 normalized — 1 failed"


def test_worker_rejects_command_line_use_and_malformed_stdin():
    proc = subprocess.run(
        [sys.executable, str(Path(W.__file__)), "--help"],
        input="not-json", capture_output=True, text=True, check=False,
    )
    assert proc.returncode == 1
    event = json.loads(proc.stdout)
    assert event["type"] == "fatal_error"
    assert event["protocol_version"] == 5
    assert "Usage:" not in proc.stdout


def test_dependency_check_success_is_structured(capsys):
    with (
        patch.object(W.C, "install_signal_handlers"),
        patch.object(W.C, "find_tools", return_value={}),
    ):
        assert W.run({"protocol_version": 5, "operation": "check_dependencies"}) == 0
    captured = capsys.readouterr()
    assert captured.err == ""
    event = json.loads(captured.out)
    assert event == {
        "protocol_version": 5, "operation": "check_dependencies", "type": "result", "ok": True
    }


def test_dependency_check_failure_is_one_structured_error(capsys):
    with (
        patch.object(W, "_read_request", return_value={"protocol_version": 5, "operation": "check_dependencies"}),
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
        **C._blank_row(source),
        "status": "READY",
        "_analysis_cache_entry": cache_entry,
    }

    def preview(paths, tools, on_progress, on_result, **kwargs):
        on_progress(1, 1, paths[0], "processing")
        on_result(row, 1, 1)
        return [row]

    with (
        patch.object(W.C, "install_signal_handlers"),
        patch.object(W.C, "find_tools", return_value={}),
        patch.object(W.C, "preview_paths", side_effect=preview),
    ):
        code = W.run({"protocol_version": 5, "operation": "analyze", "paths": [source]})

    events = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert code == 0
    assert [event["type"] for event in events] == ["progress", "file_done", "result"]
    assert all(event["protocol_version"] == 5 and event["operation"] == "analyze" for event in events)
    assert events[1]["analysis_cache_entry"] == cache_entry
    assert set(events[1]["row"]) == set(C.PREVIEW_COLUMNS)
    assert set(events[-1]) == {"protocol_version", "operation", "type", "summary", "counts"}
    assert events[-1]["counts"]["READY"] == 1


@pytest.mark.parametrize("operation, function", [
    ("analyze", "preview_file"), ("normalize", "process_file"), ("restore", "restore_file"),
])
def test_worker_reports_each_start_before_its_result(tmp_path, capsys, operation, function):
    paths = [str(tmp_path / f"{index}.mp3") for index in range(6)]
    for path in paths:
        Path(path).write_bytes(b"fixture")
    first_four = threading.Barrier(4, timeout=5)

    def work(src, tools, **kwargs):
        if src in paths[:4]:
            first_four.wait()  # Passes only while four tracks run at once.
        if src == paths[1]:
            raise RuntimeError("fixture failure")
        return {**C._blank_row(src), "status": "NORMAL" if operation == "analyze" else "ALREADY_NORMAL"}

    with (
        patch.object(W.C, "install_signal_handlers"),
        patch.object(W.C, "find_tools", return_value={}),
        patch.object(C.os, "cpu_count", return_value=8),
        patch.object(W.C, function, side_effect=work),
    ):
        assert W.run({"protocol_version": 5, "operation": operation, "paths": paths}) == 2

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

    def work(path):
        C._cancelled.set()
        C._check_cancelled()

    try:
        with pytest.raises(C.CancelledError):
            C._run_batch(
                [str(index) for index in range(12)], work, max_workers, None,
                on_result=lambda *args: results.append(args), on_start=started.append,
            )
    finally:
        C._cancelled.clear()
    assert 1 <= len(started) <= max_workers
    assert not results


@pytest.mark.parametrize("operation, function", [("normalize", "process_paths"), ("restore", "restore_paths")])
def test_worker_returns_result_and_exit_two_for_file_failure(capsys, operation, function):
    row = {**C._blank_row("/song.mp3"), "status": "FAILED", "warnings": "bad input"}
    with (
        patch.object(W.C, "install_signal_handlers"),
        patch.object(W.C, "find_tools", return_value={}),
        patch.object(W.C, function, return_value=[row]) as batch,
    ):
        code = W.run({"protocol_version": 5, "operation": operation, "paths": ["/song.mp3"]})
    assert batch.call_args.args[0] == ["/song.mp3"]
    event = json.loads(capsys.readouterr().out)
    assert code == 2
    assert event == {"protocol_version": 5, "operation": operation, "type": "result",
                     "summary": "1 file processed — 1 failed", "counts": {"FAILED": 1, "warnings": 0}}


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
        "RESTORED", "SKIPPED_NOT_MP3", "SKIPPED_NOT_FOUND", "FAILED",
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


def test_appkit_filters_canonical_duplicates_and_temporary_folders_before_listing():
    source = (Path(__file__).parents[1] / "app" / "main.m").read_text()
    assert "canonicalInputPath:" in source
    assert "stringByResolvingSymlinksInPath" in source
    assert f'@"{C.WORK_SUFFIX}"' in source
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
    assert "LUFSpotWorkerProtocolVersion = 5" in source
    assert '@"analysis_cache_entry"' in source
    assert "analysisCachePath" not in source
    for removed_flag in ("--dry-run", "--progress", "--cache-json", "--output-dir", "--no-notify"):
        assert removed_flag not in source


def test_appkit_quit_and_nonblocking_finalizer_contracts():
    source = (Path(__file__).parents[1] / "app" / "main.m").read_text()
    quit_handler = source.split("- (NSApplicationTerminateReply)applicationShouldTerminate:", 1)[1].split("#pragma mark", 1)[0]
    finalizer = source.split("- (void)taskDidTerminate:", 1)[1].split("\n- (void)", 1)[0]
    assert "return NSTerminateLater;" in quit_handler
    assert "self.terminationPending = YES;" in quit_handler
    assert "replyToApplicationShouldTerminate:YES" in finalizer
    assert "readDataToEndOfFile" not in finalizer


def request_worker(tools, **request):
    result = subprocess.run(
        [sys.executable, str(Path(W.__file__))],
        input=json.dumps({"protocol_version": W.PROTOCOL_VERSION, **request}),
        capture_output=True, text=True, env=tools["env"], timeout=60,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    events = [json.loads(line) for line in result.stdout.splitlines()]
    assert events[-1]["type"] == "result"
    assert sum(event["type"] in {"result", "fatal_error"} for event in events) == 1
    return events, [event for event in events if event["type"] == "file_done"]


@pytest.mark.integration
def test_worker_changes_and_restores_only_the_requested_files(tools, temp_dir, generate_mp3):
    album = temp_dir / "Library" / "Artist" / "Album"
    album.mkdir(parents=True)
    paths = [
        str(generate_mp3(f"Library/Artist/Album/{name}.mp3", src_filter="volume=2", duration=1))
        for name in ("first", "untouched", "last")
    ]
    originals = {path: Path(path).read_bytes() for path in paths}
    selected = [paths[0], paths[2]]

    def current():
        return {path: Path(path).read_bytes() for path in paths}

    events, done = request_worker(tools, operation="analyze", paths=selected, target_lufs=-18.5)
    entries = {event["row"]["input_path"]: event["analysis_cache_entry"] for event in done}
    assert set(entries) == set(selected)
    assert all(event["row"]["status"] in {"READY", "CAP_READY"} for event in done)
    assert all(event["row"]["can_restore"] is False for event in done)
    assert all(event["total"] == 2 for event in events if event["type"] in {"progress", "file_done"})
    assert current() == originals

    events, done = request_worker(
        tools, operation="normalize", paths=selected, target_lufs=-18.5,
        analysis_cache={"version": 1, "entries": entries},
    )
    assert {event["row"]["input_path"] for event in done} == set(selected)
    for event in done:
        assert event["row"]["status"] in {"NORMALIZED", "CAP_NORMALIZED"}
        assert event["row"]["can_restore"] is True
        assert float(event["row"]["target_lufs"]) == -18.5
        assert "analysis_cache_entry" not in event  # The measured file no longer exists.
    assert {path for path in paths if current()[path] != originals[path]} == set(selected)

    # Stale entries are refused by fingerprint, not trusted.
    events, done = request_worker(tools, operation="restore", paths=selected,
                                  analysis_cache={"version": 1, "entries": entries})
    assert [event["row"]["status"] for event in done] == ["RESTORED", "RESTORED"]
    assert events[-1]["counts"]["RESTORED"] == 2
    assert current() == originals
    assert sorted(os.listdir(album)) == ["first.mp3", "last.mp3", "untouched.mp3"]


@pytest.mark.integration
@pytest.mark.parametrize("operation", ["analyze", "normalize", "restore"])
def test_worker_lists_a_symlinked_duplicate_once(tools, temp_dir, generate_mp3, operation):
    """The app must accept a result count below the number of requested paths."""
    song = generate_mp3("song.mp3", src_filter="volume=2", duration=1)
    if operation == "restore":
        assert C.process_file(str(song), tools)["status"] == "NORMALIZED"
    alias = temp_dir / "alias.mp3"
    alias.symlink_to(song)
    _, done = request_worker(tools, operation=operation, paths=[str(song), str(alias)])
    assert [event["row"]["input_path"] for event in done] == [str(song)]
    assert done[0]["row"]["status"] in {"READY", "NORMALIZED", "RESTORED"}
