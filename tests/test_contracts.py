"""Focused regression tests for cross-layer safety contracts."""

from __future__ import annotations

import os
import signal
import subprocess
import sys
from pathlib import Path
from unittest.mock import patch

import lufspot_cli as CLI
import lufspot_core as C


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
