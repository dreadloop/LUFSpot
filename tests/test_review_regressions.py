"""Regressions for gain convergence, metadata fields, and truthful publication."""

import errno
import shutil
from unittest.mock import patch

import lufspot_core as C
import pytest
from mutagen.id3 import APIC, ID3, SYLT


@pytest.mark.parametrize("lufs", [-58.25, 30.25, -52.625])
def test_large_uncapped_gain_needs_no_corrective_rewrite(lufs):
    plan = C.choose_gain(lufs, -90)
    gain = plan.steps * C.EXACT_STEP_DB
    assert abs(lufs + gain - C.TARGET_LUFS) <= C.NO_CHANGE_BAND_DB
    assert C.choose_gain(lufs + gain, -90 + gain).steps == 0


@pytest.mark.parametrize("target", [-30, -18.5, -14, -5])
@pytest.mark.parametrize("offset", [-0.8, 0.8])
def test_acceptance_band_includes_decimal_boundary(target, offset):
    assert C.choose_gain(target + offset, -10, target).steps == 0
    outside = C.choose_gain(target + offset * 1.000001, -10, target)
    assert outside.steps != 0


@pytest.mark.parametrize("kind", ["artwork_mime", "artwork_type", "lyrics_format", "lyrics_type"])
def test_full_id3_fields_must_survive(tmp_path, kind):
    original, result = tmp_path / "original.mp3", tmp_path / "result.mp3"
    original.write_bytes(b"dummy audio")
    tags = ID3()
    tags.add(APIC(encoding=3, mime="image/jpeg", type=3, desc="cover", data=b"artwork"))
    tags.add(SYLT(encoding=3, lang="eng", format=1, type=1, desc="lyrics", text=[("hello", 100)]))
    tags.save(original)
    shutil.copyfile(original, result)
    modified = ID3(result)
    if kind == "artwork_mime":
        modified.getall("APIC")[0].mime = "image/png"
    elif kind == "artwork_type":
        modified.getall("APIC")[0].type = 4
    elif kind == "lyrics_format":
        modified.getall("SYLT")[0].format = 2
    else:
        modified.getall("SYLT")[0].type = 2
    modified.save(result)
    assert not C._compare_id3_frames(str(original), str(result))[0]


@pytest.mark.parametrize("operation", [C.preview_paths, C.process_paths])
def test_empty_paths_do_not_touch_files_or_tools(tmp_path, operation):
    output = tmp_path / "output"
    rows, root = operation([], {}, output_root=str(output))
    assert rows == []
    assert root == str(output / C.OUTPUT_FOLDER_NAME)
    assert not output.exists()


def test_report_publication_never_replaces_an_existing_file(tmp_path):
    report = tmp_path / "report.csv"
    report.write_bytes(b"unrelated content")
    with pytest.raises(C.ToolError, match="Report already exists"):
        C.write_csv(str(report), [{"input_path": "song.mp3"}])
    assert report.read_bytes() == b"unrelated content"
    assert not list(tmp_path.glob("*.lufspot_tmp"))


def test_report_collision_during_write_preserves_other_writer(tmp_path):
    report = tmp_path / "report.csv"

    def rows():
        yield {"input_path": "song.mp3"}
        report.write_bytes(b"another writer")

    with pytest.raises(C.ToolError, match="Report already exists"):
        C.write_csv(str(report), rows())
    assert report.read_bytes() == b"another writer"
    assert not list(tmp_path.glob("*.lufspot_tmp"))


@pytest.mark.parametrize("failure", ["no_copy", "verify", "publish", "missing", "unsupported"])
def test_apply_returns_only_published_output_paths(tmp_path, failure):
    source, destination = tmp_path / "source.mp3", tmp_path / "out.mp3"
    source.write_bytes(b"source audio")
    if failure == "missing":
        source.unlink()
    elif failure == "unsupported":
        source = source.with_suffix(".wav")
        source.touch()
    analysis = {"ok": True, "integrated_lufs": -14 if failure == "no_copy" else -20,
                "true_peak_dbtp": -10, "probe_info": {"codec": "mp3"}}
    checks = {"resulting_lufs": -14, "resulting_tp": -4}
    with (patch.object(C, "analyze", return_value=analysis),
          patch.object(C, "apply_lossless_gain", side_effect=lambda src, dst, *args: shutil.copyfile(src, dst)),
          patch.object(C, "verify", return_value=(failure != "verify", checks)),
          patch.object(C, "_publish_candidate", side_effect=OSError(errno.ENOSPC, "disk full"))):
        row = C.process_file(str(source), str(destination), {})
    assert row["status"] not in {"NORMALIZED", "CAP_NORMALIZED"}
    assert row["output_path"] == ""
    assert row["resulting_lufs"] == row["resulting_tp"] == ""
    assert row["actual_mp3_gain_db"] == ("+0.00" if failure == "no_copy" else "")
    assert not destination.exists()
    assert not list(tmp_path.glob("*.lufspot_verify_tmp"))
    if source.exists() and failure != "unsupported":
        assert source.read_bytes() == b"source audio"


@pytest.mark.integration
def test_real_large_gain_is_idempotent(generate_mp3, tools, temp_dir):
    baseline = generate_mp3("baseline.mp3", src_filter="volume=1", duration=2)
    loudness = C.analyze(str(baseline), tools)["integrated_lufs"]
    # Encoder/measurement builds can shift this narrow rounding case. Start
    # near the middle of its interval, then scan offsets until it is observed.
    measurements = []
    for index, offset in enumerate([0, -0.01, 0.01, -0.02, 0.02, -0.04, 0.04, -0.08, 0.08]):
        source = generate_mp3(f"quiet-{index}.mp3", src_filter=f"volume={-43.28 + offset - loudness}dB", duration=2)
        measured = C.analyze(str(source), tools)["integrated_lufs"]
        measurements.append(measured)
        approximate_steps = C._round_half_away_from_zero((C.TARGET_LUFS - measured) / C.STEP_DB)
        if abs(measured + approximate_steps * C.EXACT_STEP_DB - C.TARGET_LUFS) > C.NO_CHANGE_BAND_DB:
            break
    else:
        pytest.fail(f"could not generate the approximate-rounding miss: {measurements}")
    before = source.read_bytes()
    destination, repeat = temp_dir / "normalized.mp3", temp_dir / "repeat.mp3"
    first = C.process_file(str(source), str(destination), tools)
    assert first["status"] == "NORMALIZED", first
    assert abs(float(first["resulting_lufs"]) - C.TARGET_LUFS) <= C.NO_CHANGE_BAND_DB
    normalized = destination.read_bytes()
    second = C.process_file(str(destination), str(repeat), tools)
    assert second["status"] == "ALREADY_NORMAL", second
    assert not repeat.exists()
    assert source.read_bytes() == before
    assert destination.read_bytes() == normalized


@pytest.mark.integration
def test_real_candidate_with_changed_lyrics_fields_is_rejected(generate_mp3, tools, temp_dir):
    source = generate_mp3("lyrics.mp3", duration=1)
    tags = ID3(source)
    tags.add(SYLT(encoding=3, lang="eng", format=1, type=1, desc="lyrics", text=[("hello", 100)]))
    tags.save(source)
    before = source.read_bytes()
    apply = C.apply_lossless_gain

    def changed_gain(src, dst, steps, tools):
        apply(src, dst, steps, tools)
        tags = ID3(dst)
        tags.getall("SYLT")[0].format = 2
        tags.save(dst)

    destination = temp_dir / "rejected.mp3"
    with patch.object(C, "apply_lossless_gain", side_effect=changed_gain):
        row = C.process_file(str(source), str(destination), tools)
    assert row["status"] == "FAILED", row
    assert "metadata" in row["warnings"]
    assert row["output_path"] == row["resulting_lufs"] == ""
    assert not destination.exists()
    assert not list(temp_dir.glob("*.lufspot*_tmp"))
    assert source.read_bytes() == before


def test_analysis_rejects_misnamed_non_mp3_before_measurement():
    with (patch.object(C, "_probe_all", return_value={"codec": "pcm_s16le", "sample_rate": 44100}),
          patch.object(C, "measure_integrated_lufs", return_value=-20) as loudness,
          patch.object(C, "measure_true_peak", return_value=-10) as peak):
        analysis = C.analyze("misnamed.mp3", {})
    assert not analysis["ok"]
    assert "MP3" in analysis["error"]
    loudness.assert_not_called()
    peak.assert_not_called()


@pytest.mark.integration
def test_misnamed_wave_is_failed_without_output_or_changed_source(tools, tmp_path):
    import wave

    source = tmp_path / "misnamed.mp3"
    with wave.open(str(source), "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(44100)
        wav.writeframes(b"\0\0" * 44100)
    original = source.read_bytes()
    destination = tmp_path / "out.mp3"
    legacy = C.make_analysis_cache_entry(str(source), {
        "ok": True, "integrated_lufs": -20, "true_peak_dbtp": -10,
        "error": None, "probe_info": {"codec": "pcm_s16le"},
    })
    for cache in (None, {str(source): legacy}):
        for operation in (C.preview_file, C.process_file):
            row = operation(str(source), str(destination), tools, analysis_cache=cache)
            assert row["status"] == "FAILED", row
        assert "does not contain MP3 audio" in row["warnings"]
    assert source.read_bytes() == original
    assert not destination.exists()
    assert not list(tmp_path.glob("*.lufspot*_tmp"))


@pytest.mark.parametrize("probe", [{"codec": "pcm_s16le"}, {}, {"codec": "mp3"}])
def test_cache_reuse_requires_mp3_codec(tmp_path, probe):
    source = tmp_path / "legacy.mp3"
    source.write_bytes(b"byte-identical source")
    analysis = {"ok": True, "integrated_lufs": -20, "true_peak_dbtp": -10,
                "error": None, "probe_info": probe}
    entry = C.make_analysis_cache_entry(str(source), analysis)
    document = {"version": C.ANALYSIS_CACHE_VERSION, "entries": {str(source): entry}}
    # A structurally valid version-1 cache remains loadable, but stale codec
    # assumptions must not bypass today's analysis policy.
    assert C.validate_analysis_cache_document(document)
    cached = C.cached_analysis_for(str(source), document["entries"])
    assert (cached == analysis) == (probe.get("codec") == "mp3")
    fresh = {"ok": False, "error": "not MP3", "probe_info": probe}
    with patch.object(C, "analyze", return_value=fresh) as analyze:
        row = C.preview_file(str(source), str(tmp_path / "out.mp3"), {}, analysis_cache=document["entries"])
    assert analyze.call_count == (0 if probe.get("codec") == "mp3" else 1)
    assert row["status"] == ("READY" if probe.get("codec") == "mp3" else "FAILED")


@pytest.mark.parametrize("operation", [C.preview_file, C.process_file])
@pytest.mark.parametrize("failure", ["fingerprint", "analyze"])
def test_early_analysis_errors_keep_only_preview_destination(tmp_path, operation, failure):
    source, destination = tmp_path / "source.mp3", tmp_path / "out.mp3"
    source.write_bytes(b"source")
    with patch.object(C, "input_fingerprint" if failure == "fingerprint" else "analyze",
                      side_effect=C.ToolError("inconclusive analysis")):
        row = operation(str(source), str(destination), {})
    assert row["status"] == "FAILED"
    assert row["output_path"] == (str(destination) if operation is C.preview_file else "")
    assert row["actual_mp3_gain_db"] == ""
    assert row["warnings"] == "inconclusive analysis"
    assert not destination.exists()


def test_degenerate_audio_attenuation_obeys_gain_cap():
    plan = C.choose_gain(86, float("-inf"))
    assert plan.ideal_gain_db == -100
    assert plan.steps == -C.MAX_STEPS
    assert C.choose_gain(-114, float("-inf")).steps == 0


def test_id3_serialization_failure_has_metadata_diagnostic(tmp_path):
    original, result = tmp_path / "original.mp3", tmp_path / "result.mp3"
    original.write_bytes(b"dummy audio")
    tags = ID3()
    tags.add(APIC(encoding=3, mime="image/jpeg", type=3, desc="cover", data=b"artwork"))
    tags.save(original)
    shutil.copyfile(original, result)
    assert C._compare_id3_frames(str(original), str(result)) == (True, [], [])
    with patch.object(APIC, "_writeData", side_effect=ValueError("malformed payload")):
        with pytest.raises(C.ToolError, match="Could not verify ID3 frame APIC:cover: malformed payload"):
            C._compare_id3_frames(str(original), str(result))
