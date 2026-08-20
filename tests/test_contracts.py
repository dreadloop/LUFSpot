"""Focused regression tests for cross-layer safety contracts."""

from __future__ import annotations

import os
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
