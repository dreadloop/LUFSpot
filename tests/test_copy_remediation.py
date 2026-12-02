"""Copy decisions that change summaries, recovery advice, or destination names."""

import errno
from pathlib import Path
from unittest.mock import patch

import lufspot_core as C
import pytest


def test_summary_counts_warning_files_without_double_counting_failures():
    rows = [
        {**C._blank_row("a.mp3", ""), "status": "READY", "warnings": "one; two"},
        {**C._blank_row("b.mp3", ""), "status": "FAILED", "warnings": "read failed"},
        {**C._blank_row("c.wav", ""), "status": "SKIPPED_NOT_MP3", "warnings": "unsupported"},
    ]
    counts, summary = C.summarize(rows)
    assert counts == {"READY": 1, "FAILED": 1, "SKIPPED_NOT_MP3": 1, "warnings": 1}
    assert summary == "3 files processed — 1 ready — 1 skipped — 1 file with warnings — 1 failed"
    rows[1]["status"] = "CAP_READY"
    counts, summary = C.summarize(rows)
    assert counts["warnings"] == 2
    assert "2 files with warnings" in summary
    assert C.summarize(rows[:1])[1].startswith("1 file processed")
    assert C.summarize([])[1] == "0 files processed"


@pytest.mark.parametrize("filename, expected", [
    ("input", "Cannot read the input file. Check its permissions."),
    ("output", "Cannot write to the output folder. Choose a writable folder."),
    ("unknown", "Permission denied. Check the file and folder permissions."),
])
def test_copy_permission_errors_identify_known_failing_file(tmp_path, filename, expected):
    source = tmp_path / "source.mp3"
    source.write_bytes(b"untouched source")
    destination = tmp_path / "out" / "song.mp3"

    def denied(src, dst):
        path = src if filename == "input" else dst if filename == "output" else None
        raise PermissionError(errno.EACCES, "denied", path)

    with patch.object(C, "_copy_input", side_effect=denied), patch.object(C, "_run") as gain:
        with pytest.raises(C.ToolError, match=expected):
            C.apply_lossless_gain(str(source), str(destination), 1, {})
    gain.assert_not_called()
    assert source.read_bytes() == b"untouched source"
    assert not destination.exists()
    assert not list(tmp_path.rglob("*.lufspot_tmp"))


def test_analysis_filesystem_error_preserves_actionable_read_guidance(tmp_path):
    source = tmp_path / "source.mp3"
    error = PermissionError(errno.EACCES, "denied", str(source))
    with patch.object(C, "_probe_all", side_effect=error):
        result = C.analyze(str(source), {})
    assert result["ok"] is False
    assert "Cannot read the input file. Check its permissions." in result["error"]


@pytest.mark.parametrize("bundled, remedy", [("1", "Reinstall LUFSpot."), ("0", "Run ./setup.sh")])
def test_metadata_dependency_remedy_matches_runtime(monkeypatch, bundled, remedy):
    monkeypatch.setattr(C, "MUTAGEN_AVAILABLE", False)
    monkeypatch.setenv("LUFSPOT_BUNDLED_RUNTIME", bundled)
    with pytest.raises(C.ToolError, match=remedy):
        C.find_tools()


def test_renamed_output_excludes_existing_and_legacy_generated_folders(tmp_path):
    library = tmp_path / "Library"
    library.mkdir()
    source = library / "source.mp3"
    source.touch()
    for folder in (C.OUTPUT_FOLDER_NAME, "Normalized Audio"):
        output = tmp_path / folder
        output.mkdir()
        (output / "previous.mp3").touch()
    alias = tmp_path / "legacy-alias"
    alias.symlink_to(tmp_path / "Normalized Audio", target_is_directory=True)
    items, output_root = C._collect_items(
        [str(library), str(alias / "previous.mp3"), str(tmp_path / C.OUTPUT_FOLDER_NAME)],
        output_root_override=str(tmp_path),
    )
    assert [path for path, _ in items] == [str(source)]
    assert Path(output_root).name == "LUFSpot Normalized Audio"


@pytest.mark.parametrize("operation", ["makedirs", "mkstemp"])
def test_processing_output_permission_failure_gives_output_remedy(tmp_path, operation):
    source = tmp_path / "source.mp3"
    source.write_bytes(b"source")
    destination = tmp_path / "out" / "song.mp3"
    analysis = {"ok": True, "integrated_lufs": -20.0, "true_peak_dbtp": -10.0,
                "error": None, "probe_info": {"codec": "mp3"}}
    owner = C.os if operation == "makedirs" else C.tempfile
    with (patch.object(C, "analyze", return_value=analysis),
          patch.object(owner, operation, side_effect=PermissionError(errno.EACCES, "denied")),
          patch.object(C, "apply_lossless_gain") as gain):
        row = C.process_file(str(source), str(destination), {})
    assert row["status"] == "FAILED"
    assert "Cannot write to the output folder. Choose a writable folder." in row["warnings"]
    assert row["output_path"] == ""
    gain.assert_not_called()
    assert source.read_bytes() == b"source"


@pytest.mark.parametrize("lufs, true_peak, planned, applied", [
    (-18.5, -10.0, "Boost by +4.5 dB toward -14 LUFS.", "Boosted by +4.5 dB toward -14 LUFS."),
    (-10.0, -2.0, "Reduce by 4.5 dB toward -14 LUFS.", "Reduced by 4.5 dB toward -14 LUFS."),
    (-20.0, -3.0, "Boost limited to +1.5 dB by the -1 dBTP ceiling (requested +6.0 dB).",
     "Boost limited to +1.5 dB by the -1 dBTP ceiling (requested +6.0 dB)."),
])
def test_published_row_describes_applied_gain_instead_of_the_plan(
        tmp_path, lufs, true_peak, planned, applied):
    source = tmp_path / "source.mp3"
    source.write_bytes(b"source")
    destination = tmp_path / "out" / "source.mp3"
    analysis = {
        "ok": True, "integrated_lufs": lufs, "true_peak_dbtp": true_peak,
        "error": None, "probe_info": {"codec": "mp3"},
        "_fingerprint": C.input_fingerprint(str(source)),
    }

    def fake_apply(src, dst, steps, tools):
        Path(dst).write_bytes(b"verified candidate")

    checks = {"resulting_lufs": -14.0, "resulting_tp": -2.0}
    with (
        patch.object(C, "analyze", return_value=analysis),
        patch.object(C, "apply_lossless_gain", side_effect=fake_apply),
        patch.object(C, "verify", return_value=(True, checks)),
        patch.object(C, "make_analysis_cache_entry", return_value={}),
    ):
        preview = C.preview_file(str(source), str(destination), {})
        row = C.process_file(str(source), str(destination), {})
    assert preview["reason"] == planned
    assert row["output_path"] == str(destination)
    assert row["reason"] == applied


def test_reduction_and_rounded_headroom_copy_preserve_gain_decisions():
    reduction = C.choose_gain(-10.0, -2.0)
    assert reduction.steps == -3
    assert reduction.reason == "Reduce by 4.5 dB toward -14 LUFS."
    capped = C.choose_gain(-20.0, -2.504)
    assert capped.steps == 0
    assert capped.reason == "Safe boost limit: 1.50 dB. No gain step fits within the -1 dBTP ceiling."
    over_full_scale = C.choose_gain(-20.0, 1.6)
    assert over_full_scale.steps == 0
    assert over_full_scale.reason == "True peak: +1.6 dBTP. At or above the -1 dBTP ceiling, so no boost will be applied."
    unknown_peak = C.choose_gain(-20.0, float("-inf"))
    assert unknown_peak.steps == 0
    assert "silent" not in unknown_peak.reason
    assert unknown_peak.warnings == ["True peak could not be measured. No boost will be applied."]
