"""Regressions for input stability, metadata preservation, and cleanup."""

import errno
import os
import shutil
import subprocess
from pathlib import Path
from unittest.mock import Mock, patch

import lufspot_core as C
import pytest
from mutagen.apev2 import APEv2
from mutagen.id3 import ID3, TIT2

ANALYSIS = {"ok": True, "integrated_lufs": -20.0, "true_peak_dbtp": -10.0,
            "error": None, "probe_info": {"codec": "mp3"}}


def test_preview_rejects_input_edited_during_analysis(tmp_path):
    source = tmp_path / "source.mp3"
    source.write_bytes(b"old audio")

    def analyze(*args):
        source.write_bytes(b"new audio")
        return ANALYSIS

    with patch.object(C, "analyze", side_effect=analyze):
        row = C.preview_file(str(source), str(tmp_path / "out.mp3"), {})
    assert row["status"] == "FAILED"
    assert "changed during analysis" in row["warnings"]
    assert "_analysis_cache_entry" not in row


def test_fingerprint_rejects_replacement_during_hash(tmp_path):
    source = tmp_path / "source.mp3"
    source.write_bytes(b"old audio")
    original_hash = C._sha256

    def changed(path):
        digest = original_hash(path)
        replacement = tmp_path / "replacement"
        replacement.write_bytes(b"new audio")
        os.replace(replacement, source)
        return digest

    with patch.object(C, "_sha256", side_effect=changed), pytest.raises(C.ToolError, match="changed while it was being checked"):
        C.input_fingerprint(source)


def test_preview_cache_keeps_measured_fingerprint(tmp_path):
    source = tmp_path / "source.mp3"
    source.write_bytes(b"old audio")
    before = C.input_fingerprint(source)
    real_entry = C.make_analysis_cache_entry

    def entry(path, analysis):
        source.write_bytes(b"new audio")
        return real_entry(path, analysis)

    with patch.object(C, "analyze", return_value=ANALYSIS), patch.object(C, "make_analysis_cache_entry", side_effect=entry):
        row = C.preview_file(str(source), str(tmp_path / "out.mp3"), {})
    cached = row["_analysis_cache_entry"]
    assert cached["fingerprint"] == before
    assert C.cached_analysis_for(str(source), {str(source): cached}) is None


def test_input_edit_during_verification_prevents_publication(tmp_path):
    source, destination = tmp_path / "source.mp3", tmp_path / "out.mp3"
    source.write_bytes(b"old audio")

    def verify(*args, **kwargs):
        source.write_bytes(b"new audio")
        return True, {}

    with (patch.object(C, "analyze", return_value=ANALYSIS),
          patch.object(C, "apply_lossless_gain", side_effect=lambda src, dst, *args: shutil.copyfile(src, dst)),
          patch.object(C, "verify", side_effect=verify)):
        row = C.process_file(str(source), str(destination), {})
    assert row["status"] == "FAILED"
    assert not destination.exists()
    assert not list(tmp_path.glob("*.lufspot_verify_tmp"))


def test_inner_cleanup_failure_retains_ownership_and_original_error(tmp_path):
    source = tmp_path / "source.mp3"
    source.write_bytes(b"audio")
    owned = set(C._inflight_tmps)
    with (patch.object(C, "_run", side_effect=C.ToolError("gain failed")),
          patch.object(C.os, "unlink", side_effect=PermissionError("busy")),
          pytest.raises(C.ToolError, match="gain failed")):
        C.apply_lossless_gain(str(source), str(tmp_path / "out.mp3"), 1, {"mp3rgain": "fake"})
    retained = C._inflight_tmps - owned
    assert len(retained) == 1
    assert all(Path(path).exists() for path in retained)
    C.cleanup_inflight_tmps()
    assert not retained.intersection(C._inflight_tmps)
    assert all(not Path(path).exists() for path in retained)


def test_content_root_alias_stays_inside_output(tmp_path):
    library = tmp_path / "library"
    library.mkdir()
    source = library / "track.mp3"
    source.write_bytes(b"audio")
    alias = tmp_path / "alias"
    alias.symlink_to(library, target_is_directory=True)
    output = tmp_path / "out"
    destinations, output_root = C._build_destinations([str(source)], str(output), {str(source): str(alias)})
    assert destinations == [(str(source), str(Path(output_root) / "track.mp3"))]


def test_output_subdirectory_symlink_cannot_escape(tmp_path):
    library, output, elsewhere = (tmp_path / name for name in ("library", "out", "elsewhere"))
    for folder in (library / "album", output / C.OUTPUT_FOLDER_NAME, elsewhere):
        folder.mkdir(parents=True)
    source = library / "album" / "track.mp3"
    source.write_bytes(b"audio")
    (output / C.OUTPUT_FOLDER_NAME / "album").symlink_to(elsewhere, target_is_directory=True)
    with pytest.raises(C.ToolError, match="outside the output folder"):
        C._build_destinations([str(source)], str(output), {str(source): str(library)})
    assert not list(elsewhere.iterdir())


def test_failed_report_write_preserves_previous_report(tmp_path):
    report = tmp_path / "report.csv"
    report.write_bytes(b"previous report")

    def rows():
        yield {"input_path": "song.mp3", "status": "NORMALIZED"}
        raise OSError(errno.ENOSPC, "disk full")

    with pytest.raises(C.ToolError, match="Disk full"):
        C.write_csv(str(report), rows())
    assert report.read_bytes() == b"previous report"
    assert not list(tmp_path.glob("*.lufspot_tmp"))
    new_report = tmp_path / "new-report.csv"
    C.write_csv(str(new_report), [{"input_path": "song\nname.mp3", "status": "NORMALIZED"}])
    assert '"song\nname.mp3"' in new_report.read_text()


@pytest.mark.parametrize("metadata", ["ape_text", "ape_artwork", "id3v1"])
def test_metadata_loss_is_rejected_even_with_unchanged_id3v2(tmp_path, metadata):
    original, result = tmp_path / "original.mp3", tmp_path / "result.mp3"
    original.write_bytes(b"dummy audio")
    tags = ID3()
    tags.add(TIT2(encoding=3, text="Title"))
    tags.save(original)
    shutil.copyfile(original, result)
    if metadata.startswith("ape"):
        ape = APEv2()
        ape["Title" if metadata == "ape_text" else "Cover Art (Front)"] = "APE title" if metadata == "ape_text" else b"cover.jpg\0\x01\x02"
        ape.save(original)
    else:
        with original.open("ab") as stream:
            stream.write(b"TAG" + b"Title" + bytes(120))
    assert C._compare_id3_frames(str(original), str(result))[0] is False
    shutil.copyfile(original, result)
    assert C._compare_id3_frames(str(original), str(result))[0] is True


@pytest.mark.integration
@pytest.mark.parametrize("artwork", [False, True])
def test_real_gain_checks_ape_and_id3v1(tools, tmp_path, artwork):
    source, result = tmp_path / "original.mp3", tmp_path / "result.mp3"
    subprocess.run([tools["ffmpeg"], "-v", "error", "-f", "lavfi", "-i",
                    "anoisesrc=amplitude=0.05:duration=2:seed=2", "-c:a", "libmp3lame",
                    "-b:a", "192k", str(source)], check=True)
    ape = APEv2()
    ape["Title"] = "APE title"
    if artwork:
        ape["Cover Art (Front)"] = b"cover.jpg\0\x01\x02"
    ape.save(source)
    with source.open("ab") as stream:
        stream.write(b"TAG" + b"Title" + bytes(120))
    before = source.read_bytes()
    row = C.process_file(str(source), str(result), tools)
    assert source.read_bytes() == before
    if row["status"] == "FAILED":
        # Some mp3rgain versions rewrite APE binary items as text. Such an
        # output must be rejected, even when the artwork payload survives.
        assert artwork and "metadata" in row["warnings"], row
        assert not result.exists()
        assert not list(tmp_path.glob("*.lufspot_verify_tmp"))
    else:
        assert row["status"] in {"NORMALIZED", "CAP_NORMALIZED"}, row
        assert C._compare_other_metadata(str(source), str(result))


def test_missing_metadata_verifier_fails_closed():
    with patch.object(C, "MUTAGEN_AVAILABLE", False):
        assert C._compare_id3_frames("original", "result")[0] is False


@pytest.mark.parametrize("returncode", [0, None])
def test_group_signal_denial_requires_confirmed_child_exit(returncode):
    process = Mock(pid=999999, poll=Mock(return_value=returncode))
    with (patch.object(C, "_active_processes", {process}),
          patch.object(C.os, "killpg", side_effect=PermissionError("signal denied"))):
        if returncode is None:
            with pytest.raises(PermissionError):
                C._stop_process(process)
            assert process in C._active_processes
        else:
            C._stop_process(process)
            assert process not in C._active_processes
            process.wait.assert_called()


@pytest.mark.parametrize("added,allowed", [("artist", False), ("gain", True)])
def test_added_id3_frames_require_explicit_exemption(tmp_path, added, allowed):
    from mutagen.id3 import TPE1, TXXX

    original, result = tmp_path / "original.mp3", tmp_path / "result.mp3"
    tags = ID3()
    tags.add(TIT2(encoding=3, text="Title"))
    tags.save(original)
    shutil.copyfile(original, result)
    tags = ID3(result)
    frame = (TPE1(encoding=3, text="Unexpected artist") if added == "artist"
             else TXXX(encoding=3, desc="mp3gain_undo", text="+003,+003,N"))
    tags.add(frame)
    tags.save(result)
    ok, missing, changed = C._compare_id3_frames(str(original), str(result))
    assert ok is allowed
    assert missing == []
    assert changed == ([] if allowed else [frame.HashKey])


@pytest.mark.parametrize("phase", ["roots", "walk", "files", "destinations"])
def test_collection_observes_cancellation_without_finishing_tree(tmp_path, phase):
    source = tmp_path / "source.mp3"
    source.write_bytes(b"input")
    visited = []

    def walk(*args, **kwargs):
        if phase == "walk":
            C._cancelled.set()
        yield str(tmp_path), [], ["source.mp3", "z-second.mp3"]
        visited.append("next directory")

    real_stat = C.os.stat

    def stat(path, *args, **kwargs):
        if phase == "files" and str(path) == str(source):
            C._cancelled.set()
        return real_stat(path, *args, **kwargs)

    def collected(*args):
        C._cancelled.set()
        return [(str(source), str(tmp_path))], str(tmp_path / "out")

    try:
        if phase == "roots":
            C._cancelled.set()
        with patch.object(C.os, "walk", side_effect=walk), patch.object(C.os, "stat", side_effect=stat):
            with pytest.raises(C.CancelledError):
                if phase == "destinations":
                    with patch.object(C, "_collect_items", side_effect=collected):
                        C._build_destinations([str(tmp_path)])
                else:
                    C._collect_items([str(tmp_path)])
        assert visited == []
    finally:
        C._cancelled.clear()


def test_preview_reason_is_not_duplicated_as_a_warning(tmp_path):
    source = tmp_path / "source.mp3"
    source.write_bytes(b"input")
    with patch.object(C, "analyze", return_value=ANALYSIS):
        row = C.preview_file(str(source), str(tmp_path / "out.mp3"), {})
    assert row["reason"]
    assert row["warnings"] == ""
