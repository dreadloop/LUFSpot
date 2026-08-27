"""Focused regression tests for cross-layer safety contracts."""

from __future__ import annotations

import os
import signal
import subprocess
import sys
import time
from csv import DictReader
from io import StringIO
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import lufspot_cli as CLI
import lufspot_core as C
import pytest


def test_cli_parser_requires_values_and_supports_literal_flag_paths():
    try:
        CLI._parse_args(["--output-dir"])
    except ValueError as exc:
        assert "requires a path" in str(exc)
    else:
        raise AssertionError("missing option value was accepted")
    parsed = CLI._parse_args(["--", "--dry-run", "song.mp3"])
    assert parsed["dry_run"] is False
    assert parsed["paths"] == ["--dry-run", "song.mp3"]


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


def test_cache_schema_validation():
    assert not CLI._validate_analysis_cache({})
    assert not CLI._validate_analysis_cache({"version": C.ANALYSIS_CACHE_VERSION, "entries": {"x": {}}})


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


def test_no_reencode_rejects_unequal_decoded_lengths():
    tools = {"env": {}}
    with (
        patch.object(C, "_get_sample_rate", return_value=44100),
        patch.object(C, "_decode_raw_stream", side_effect=[iter([b"\0" * 8]), iter([b"\0" * 4])]),
    ):
        assert C.no_reencode_detected("a", "b", 0.0, tools) is False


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
    assert not Path(str(destination) + ".lufspot_verify_tmp").exists()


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
        patch.object(C.os, "replace", side_effect=OSError("disk full")),
    ):
        row = C.process_file(str(source), str(destination), {})

    assert row["status"] == "FAILED"
    assert "failed to publish verified output" in row["warnings"]
    assert destination.read_bytes() == b"published"
    assert source.read_bytes() == b"source"
    assert not Path(str(destination) + ".lufspot_verify_tmp").exists()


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

    def worker(src, dst, tools, analysis_cache=None):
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


def test_reporting_helpers_preserve_schema_escaping_and_counts(tmp_path):
    rows = [
        {**C._blank_row("a,track.mp3", "out/a.mp3"), "status": "NORMALIZED"},
        {**C._blank_row("b.mp3", ""), "status": "FAILED", "warnings": "bad, input"},
    ]
    report = tmp_path / "report.csv"
    C.write_csv(str(report), rows)
    parsed = list(DictReader(StringIO(report.read_text())))
    assert list(parsed[0]) == C.REPORT_COLUMNS
    assert parsed[0]["input_path"] == "a,track.mp3"
    assert parsed[1]["warnings"] == "bad, input"
    assert parsed[1]["output_path"] == ""

    counts, summary = C.summarize(rows)
    assert counts["NORMALIZED"] == 1
    assert counts["FAILED"] == 1
    assert counts["warnings"] == 1
    assert summary == "2 files scanned — 1 normalized — 1 warnings — 1 failed"


@pytest.mark.integration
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


def test_cli_help_is_black_box_stable():
    proc = subprocess.run(
        [sys.executable, str(Path(CLI.__file__)), "--help"],
        capture_output=True, text=True, check=False,
    )
    assert proc.returncode == 0
    assert "--check-dependencies" in proc.stdout


def test_dependency_check_success_is_structured(capsys):
    with (
        patch.object(CLI.C, "install_signal_handlers"),
        patch.object(CLI.C, "find_tools", return_value={}),
        patch.object(CLI, "_notify") as notify,
    ):
        assert CLI.main(["lufspot_cli.py", "--check-dependencies"]) == 0
    captured = capsys.readouterr()
    assert captured.err == ""
    assert '"type": "dependencies"' in captured.out
    notify.assert_not_called()


def test_dependency_check_failure_is_one_structured_error(capsys):
    with (
        patch.object(CLI.C, "install_signal_handlers"),
        patch.object(CLI.C, "find_tools", side_effect=C.ToolError("ffmpeg missing")),
        patch.object(CLI, "_notify") as notify,
    ):
        assert CLI.main(["lufspot_cli.py", "--check-dependencies"]) == 1
    captured = capsys.readouterr()
    assert captured.out == ""
    assert '"type": "error"' in captured.err
    assert '"error": "ffmpeg missing"' in captured.err
    notify.assert_not_called()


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


def test_cli_version_uses_installed_project_metadata():
    project_version = next(
        line.split('"')[1]
        for line in (Path(__file__).parents[1] / "pyproject.toml").read_text().splitlines()
        if line.startswith("version = ")
    )
    assert CLI.VERSION == project_version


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
    assert '@"SKIPPED"' not in source
    assert "click Dry Run" not in source
    assert "Dry run complete" not in source
    assert "LUFSpotStatusLabel" in source
    assert "LUFSpotStatusCounts" in source
    assert "LUFSpotStatusOrder" in source


def test_appkit_source_contracts_guard_tasks_and_wait_for_both_pipes():
    source = (Path(__file__).parents[1] / "app" / "main.m").read_text()
    assert source.count("if (self.activeTask != nil) return;") >= 3
    assert "!self.processTerminated || !self.stdoutEOF || !self.stderrEOF" in source
    task_finalizer = source.split("- (void)taskDidTerminate:", 1)[1].split("- (void)cancelCompleted", 1)[0]
    assert "readDataToEndOfFile" not in task_finalizer
    termination_handler = source.split("task.terminationHandler =", 1)[1].split("};", 1)[0]
    assert "readInBackgroundAndNotify" not in termination_handler
    assert "NSTerminateLater" in source
    assert "replyToApplicationShouldTerminate:YES" in source


def test_appkit_source_contracts_retain_diagnostics_and_results():
    source = (Path(__file__).parents[1] / "app" / "main.m").read_text()
    assert "toolTipForCell" in source
    for field in ("reason", "warnings", "resultingLufs", "resultingTruePeak"):
        assert field in source
    assert "Reveal Output in Finder" in source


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


def test_appkit_exposes_backend_returned_output_folder_after_apply():
    source = (Path(__file__).parents[1] / "app" / "main.m").read_text()
    assert "self.outputRoot = self.applyOutputPath" in source
    assert 'buttonWithTitle:@"Open Output Folder"' in source
    assert "openOutputFolder:" in source
    assert "self.openOutputBtn.hidden = !self.outputRoot.length" in source


def test_build_and_ci_enable_warning_hygiene_and_bundle_project_version():
    root = Path(__file__).parents[1]
    build = (root / "app" / "build_app.sh").read_text()
    ci = (root / ".github" / "workflows" / "ci.yml").read_text()
    assert "-Wall -Wextra -O2" in build
    assert "-Wall -Wextra -Werror app/main.m" in ci
    assert '_lufspot_version.py' in build
    assert 'plutil -replace CFBundleVersion -string "$VERSION"' in build
    assert 'plutil -replace CFBundleShortVersionString -string "$VERSION"' in build
    assert "iconutil rejected the iconset; falling back to actool" in build
    assert "xcrun actool --compile" in build
    assert 'codesign --verify --deep --strict "$APP"' in build


def test_setup_and_development_tooling_contracts():
    root = Path(__file__).parents[1]
    setup = (root / "setup.sh").read_text()
    project = (root / "pyproject.toml").read_text()
    makefile = (root / "Makefile").read_text()
    assert "sys.version_info >= (3, 10)" in setup
    assert 'binary="rsvg-convert"' in setup
    assert "head -1" not in setup
    assert "[tool.hypothesis]" not in project
    assert 'source_paths = ["backend/lufspot_core.py"]' in project
    assert '"mutmut>=3.7,<4"' in project
    assert "pip install -e '.[dev]'" in makefile
    assert not (root / "requirements-dev.txt").exists()
