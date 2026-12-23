"""Direct replacement and Restore Original: what may change, and what must not."""

import array
import math
import os
import shutil
import signal
import stat
import subprocess
import sys
import threading
import time
from pathlib import Path
from unittest.mock import patch

import lufspot_core as C
import pytest
from mutagen.apev2 import APEv2
from mutagen.id3 import ID3, TIT2

darwin_only = pytest.mark.skipif(sys.platform != "darwin", reason="macOS file attributes")
OLD = 1_500_000_000
NORMALIZED = {"NORMALIZED", "CAP_NORMALIZED"}
OPERATIONS = ["normalize", "restore"]


def leftovers(folder):
    return [path.name for path in Path(folder).rglob("*") if C.WORK_SUFFIX in path.name]


def set_undo(path, value):
    tag = APEv2(path)
    tag["MP3GAIN_UNDO"] = value
    tag.save(path)


@pytest.fixture
def ready(generate_mp3, tools):
    """Return (path, operation) where the operation has real work to do on path."""
    def make(operation, name="song.mp3", **options):
        path = generate_mp3(name, src_filter=options.pop("src_filter", "volume=2"), duration=1, **options)
        if operation == "restore":
            row = C.process_file(str(path), tools)
            assert row["status"] in NORMALIZED, row
            return path, lambda target=path: C.restore_file(str(target), tools)
        return path, lambda target=path: C.process_file(str(target), tools)
    return make


# --- Successful changes -----------------------------------------------------

@pytest.mark.parametrize("volume,sign", [("volume=0.4", 1), ("volume=8", -1)])
def test_normalize_replaces_the_file_and_restore_returns_the_exact_bytes(generate_mp3, tools, volume, sign):
    path = generate_mp3("song.mp3", src_filter=volume, duration=1, meta={"title": "Title"})
    original = path.read_bytes()
    row = C.process_file(str(path), tools)
    assert row["status"] in NORMALIZED, row
    assert float(row["actual_mp3_gain_db"]) * sign > 0
    assert row["can_restore"] is True
    assert path.read_bytes() != original
    measured = C.analyze(str(path), tools)
    assert "%.2f" % measured["integrated_lufs"] == row["resulting_lufs"]

    restored = C.restore_file(str(path), tools)
    assert restored["status"] == "RESTORED", restored
    assert float(restored["actual_mp3_gain_db"]) == -float(row["actual_mp3_gain_db"])
    assert restored["resulting_lufs"] == row["original_lufs"]
    assert restored["reason"] == "Applied %+.1f dB to undo earlier gain changes." % float(restored["actual_mp3_gain_db"])
    assert restored["can_restore"] is False
    assert path.read_bytes() == original
    assert os.listdir(path.parent) == ["song.mp3"]


def test_restore_after_two_normalizations_returns_the_first_original(generate_mp3, tools):
    path = generate_mp3("song.mp3", src_filter="volume=0.4", duration=1)
    original = path.read_bytes()
    for target in (-20, -12):
        assert C.process_file(str(path), tools, target_lufs=target)["status"] in NORMALIZED
    assert C.restore_file(str(path), tools)["status"] == "RESTORED"
    assert path.read_bytes() == original


def test_restore_may_exceed_the_boost_ceiling(generate_mp3, tools):
    """The ceiling limits boosts. An original above it must still come back."""
    path = generate_mp3("loud.mp3", src_filter="volume=12", duration=1)
    original = path.read_bytes()
    row = C.process_file(str(path), tools)
    assert float(row["original_tp"]) > C.PEAK_CEILING_DBTP, row
    restored = C.restore_file(str(path), tools)
    assert restored["status"] == "RESTORED", restored
    assert float(restored["resulting_tp"]) > C.PEAK_CEILING_DBTP
    assert path.read_bytes() == original


def test_reduction_with_silent_frames_can_be_restored(generate_mp3, tools):
    """Silence sits at the gain field's lower limit, so its bytes may not round-trip."""
    path = generate_mp3("lead-in.mp3", src_filter="volume=8,adelay=1000:all=1,apad=pad_dur=1", duration=1)
    before = C.analyze(str(path), tools)
    row = C.process_file(str(path), tools)
    assert row["status"] == "NORMALIZED", row
    assert float(row["actual_mp3_gain_db"]) < 0
    restored = C.restore_file(str(path), tools)
    assert restored["status"] == "RESTORED", restored
    assert C.analyze(str(path), tools)["integrated_lufs"] == pytest.approx(before["integrated_lufs"], abs=0.02)


def test_file_that_needs_no_gain_is_not_touched(generate_mp3, tools):
    path = generate_mp3("song.mp3", src_filter="volume=2", duration=1)
    target = round(C.analyze(str(path), tools)["integrated_lufs"], 1)
    before = path.read_bytes(), path.stat()
    row = C.process_file(str(path), tools, target_lufs=target)
    assert row["status"] == "ALREADY_NORMAL", row
    assert (path.read_bytes(), path.stat()) == before


@darwin_only
@pytest.mark.parametrize("operation", OPERATIONS)
def test_attributes_survive_and_the_modified_date_is_new(ready, operation):
    path, run = ready(operation)
    subprocess.run(["xattr", "-w", "com.example.custom", "kept", path], check=True)
    subprocess.run(["xattr", "-wx", "com.apple.metadata:_kMDItemUserTags",
                    "62706c6973743030a1015552656c0a36080a0000000000000101000000000000000200000000000000000000000000000010",
                    path], check=True)
    subprocess.run(["xattr", "-wx", "com.apple.FinderInfo", "00" * 8 + "000c" + "00" * 22, path], check=True)
    subprocess.run(["chmod", "+a", "everyone deny execute", path], check=True)
    path.chmod(0o640)
    os.utime(path, (OLD, OLD))  # Also moves the creation date back to the same moment.
    # Copying an old modified date would move the creation date by itself, so separate them.
    os.utime(path, (OLD + 5000, OLD + 5000))
    assert path.stat().st_birthtime == OLD

    def attributes():
        info = path.stat()
        listing = subprocess.run(["ls", "-le", path], check=True, capture_output=True, text=True).stdout
        names = ["com.example.custom", "com.apple.metadata:_kMDItemUserTags", "com.apple.FinderInfo"]
        values = [subprocess.run(["xattr", "-px", name, path], check=True, capture_output=True).stdout
                  for name in names]
        return info.st_mode, info.st_uid, info.st_gid, info.st_birthtime, listing.splitlines()[1:], values

    before, started = attributes(), time.time()
    assert run()["status"] in NORMALIZED | {"RESTORED"}
    assert attributes() == before
    assert path.stat().st_mtime >= started - 1


@darwin_only
def test_replacement_does_not_inherit_the_folder_acl(ready):
    path, run = ready("normalize")
    subprocess.run(["chmod", "+a", "everyone allow write,file_inherit,directory_inherit", path.parent], check=True)
    assert run()["status"] in NORMALIZED
    listing = subprocess.run(["ls", "-le", path], check=True, capture_output=True, text=True).stdout
    assert "everyone" not in listing


@pytest.mark.parametrize("operation", OPERATIONS)
def test_symlink_stays_and_its_target_changes(ready, temp_dir, operation):
    (temp_dir / "library").mkdir()
    path, run = ready(operation, "library/song.mp3")
    link = temp_dir / "link.mp3"
    link.symlink_to("library/song.mp3")
    before = path.read_bytes()
    row = run(link)
    assert row["status"] in NORMALIZED | {"RESTORED"}, row
    assert row["input_path"] == str(link)
    assert os.readlink(link) == "library/song.mp3"
    assert path.read_bytes() != before
    assert sorted(os.listdir(temp_dir)) == ["library", "link.mp3"]
    assert not leftovers(temp_dir)


# --- Refusals and failures --------------------------------------------------

def assert_untouched(path, before, row, message):
    assert row["status"] == "FAILED", row
    assert message in row["warnings"]
    assert row["actual_mp3_gain_db"] == row["resulting_lufs"] == row["resulting_tp"] == ""
    assert path.read_bytes() == before
    assert not leftovers(path.parent)


@pytest.mark.parametrize("operation", OPERATIONS)
@pytest.mark.parametrize("kind,message", [
    ("read_only", "read-only"), ("hard_link", "hard link"),
    pytest.param("locked", "locked", marks=darwin_only),
    pytest.param("deny_delete", "cannot be replaced", marks=darwin_only),
])
def test_protected_files_are_refused(ready, operation, kind, message):
    path, run = ready(operation)
    before = path.read_bytes()
    if kind == "read_only":
        path.chmod(0o444)
    elif kind == "hard_link":
        os.link(path, path.with_name("other.mp3"))
    elif kind == "locked":
        os.chflags(path, stat.UF_IMMUTABLE)
    else:
        subprocess.run(["chmod", "+a", "everyone deny delete", path], check=True)
    inode = path.stat().st_ino
    try:
        with patch.object(C, "_run_gain_tool") as gain:
            row = run()
        gain.assert_not_called()
        assert_untouched(path, before, row, message)
        assert path.stat().st_ino == inode
    finally:
        if sys.platform == "darwin":
            os.chflags(path, 0)
            subprocess.run(["chmod", "-N", path], check=True)


@pytest.mark.parametrize("operation", OPERATIONS)
def test_protection_added_during_the_run_is_respected(ready, operation):
    path, run = ready(operation)
    before = path.read_bytes()
    verify = C.verify

    def lock_after_verifying(*args, **kwargs):
        result = verify(*args, **kwargs)
        path.chmod(0o444)
        return result

    with patch.object(C, "verify", side_effect=lock_after_verifying):
        assert_untouched(path, before, run(), "read-only")


@pytest.mark.parametrize("operation", OPERATIONS)
def test_unwritable_folder_fails_clearly(ready, operation, temp_dir):
    path, run = ready(operation)
    before = path.read_bytes()
    temp_dir.chmod(0o555)
    try:
        assert_untouched(path, before, run(), "ermissions")
    finally:
        temp_dir.chmod(0o755)


@pytest.mark.parametrize("operation", OPERATIONS)
def test_failed_verification_keeps_the_file(ready, operation):
    path, run = ready(operation)
    before = path.read_bytes()
    verify = C.verify

    def fail_metadata(*args, **kwargs):
        _, checks = verify(*args, **kwargs)
        return False, {**checks, "metadata_ok": False}

    with patch.object(C, "verify", side_effect=fail_metadata):
        assert_untouched(path, before, run(), "Verification failed: metadata. The file was not changed.")


def test_decoder_rounding_does_not_block_a_restore(ready):
    """Loud tracks can decode with rounding differences above the sample tolerance."""
    path, run = ready("restore")
    with patch.object(C, "REENCODE_ABS_TOL", 0), patch.object(C, "REENCODE_REL_TOL", 0):
        assert run()["status"] == "RESTORED"


def altered_decoding(alter, *names):
    """Alter the decoded audio of the named files."""
    decode = C._decode_raw_stream

    def stream(path, *args, **kwargs):
        for chunk in decode(path, *args, **kwargs):
            if os.path.basename(path) in names:
                samples = array.array("f", chunk)
                alter(samples)
                chunk = samples.tobytes()
            yield chunk

    return patch.object(C, "_decode_raw_stream", side_effect=stream)


def slightly_louder(samples):
    for index, value in enumerate(samples):
        samples[index] = value * 1.00005


def not_a_number(samples):
    samples[0] = math.nan


@pytest.mark.parametrize("alter,names", [
    (slightly_louder, ["reapplied.mp3"]),
    (not_a_number, ["song.mp3", "reapplied.mp3"]),
])
def test_restore_requires_exact_finite_audio(ready, alter, names):
    path, run = ready("restore")
    before = path.read_bytes()
    with altered_decoding(alter, *names):
        assert_untouched(path, before, run(), "Verification failed: decoded audio. The file was not changed.")


@pytest.mark.parametrize("same_audio", [True, False])
def test_trial_undo_with_different_bytes_needs_exactly_the_same_audio(ready, same_audio):
    path, run = ready("normalize")
    before = path.read_bytes()
    undo = C.undo_lossless_gain

    def undo_with_new_title(src, dst, tools):
        undo(src, dst, tools)
        tags = ID3(dst)
        tags.add(TIT2(encoding=3, text="Different bytes"))
        tags.save(dst)

    altered = [] if same_audio else ["undone.mp3"]
    with patch.object(C, "undo_lossless_gain", side_effect=undo_with_new_title), \
            altered_decoding(slightly_louder, *altered):
        row = run()
    if same_audio:
        assert row["status"] in NORMALIZED, row
    else:
        assert_untouched(path, before, row, "This gain change could not be undone later.")


def test_restore_rejects_reencoded_audio(ready, tools):
    path, run = ready("restore")
    before = path.read_bytes()
    undo = C.undo_lossless_gain

    def reencode(src, dst, tools):
        undo(src, dst, tools)
        source = dst + ".source.mp3"
        os.rename(dst, source)
        bitrate = str(C._probe_all(source, tools)["bit_rate"])
        subprocess.run([tools["ffmpeg"], "-v", "error", "-i", source, "-c:a", "libmp3lame", "-b:a", bitrate, dst],
                       check=True)

    with patch.object(C, "undo_lossless_gain", side_effect=reencode):
        assert_untouched(path, before, run(), "decoded audio")


@pytest.mark.parametrize("operation", OPERATIONS)
def test_wrong_gain_in_the_candidate_is_rejected(ready, operation):
    path, run = ready(operation)
    before = path.read_bytes()
    gain_tool = C._run_gain_tool

    def wrong_gain(src, dst, arguments, tools):
        gain_tool(src, dst, arguments, tools)
        subprocess.run([tools["mp3rgain"], "-g", "1", dst], check=True, capture_output=True)

    with patch.object(C, "_run_gain_tool", side_effect=wrong_gain):
        assert_untouched(path, before, run(), "gain change")


@pytest.mark.parametrize("operation", OPERATIONS)
@pytest.mark.parametrize("moment", ["during_verification", "after_attributes_are_copied"])
def test_input_edited_before_the_swap_is_kept(ready, operation, moment):
    path, run = ready(operation)
    edited = path.read_bytes() + b"edited elsewhere"
    name = "verify" if moment == "during_verification" else "_flush_to_disk"
    original = getattr(C, name)

    def edit(*args, **kwargs):
        result = original(*args, **kwargs)
        path.write_bytes(edited)
        return result

    with patch.object(C, name, side_effect=edit):
        assert_untouched(path, edited, run(), "changed while LUFSpot was working on it")


@darwin_only
@pytest.mark.parametrize("operation", OPERATIONS)
def test_attribute_edited_before_the_swap_is_kept(ready, operation):
    path, run = ready(operation)
    before = path.read_bytes()
    flush = C._flush_to_disk

    def tag(candidate):
        flush(candidate)
        subprocess.run(["xattr", "-w", "com.example.late", "kept", path], check=True)

    with patch.object(C, "_flush_to_disk", side_effect=tag):
        assert_untouched(path, before, run(), "changed while LUFSpot was working on it")
    assert subprocess.run(["xattr", "-p", "com.example.late", path], check=True,
                          capture_output=True, text=True).stdout.strip() == "kept"


@pytest.mark.parametrize("operation", OPERATIONS)
@pytest.mark.parametrize("step", ["_copy_input", "_copy_attributes", "_flush_to_disk", "os.replace"])
def test_disk_and_rename_failures_keep_the_file(ready, operation, step):
    path, run = ready(operation)
    before = path.read_bytes()
    owner, name = (C.os, "replace") if step == "os.replace" else (C, step)
    with patch.object(owner, name, side_effect=OSError(28, "No space left on device")):
        assert_untouched(path, before, run(), "Disk full")


@pytest.mark.parametrize("operation", OPERATIONS)
def test_candidate_is_flushed_before_the_swap(ready, operation):
    _, run = ready(operation)
    order = []
    flush, replace = C._flush_to_disk, os.replace
    with (patch.object(C, "_flush_to_disk", side_effect=lambda path: (order.append("flush"), flush(path))),
          patch.object(C.os, "replace", side_effect=lambda *args: (order.append("replace"), replace(*args)))):
        run()
    assert order == ["flush", "replace"]


@pytest.mark.parametrize("operation", OPERATIONS)
def test_cancel_before_the_swap_keeps_the_file(ready, operation):
    path, run = ready(operation)
    before = path.read_bytes()
    flush, fingerprint, flushed = C._flush_to_disk, C.input_fingerprint, []

    def last_check(target):
        result = fingerprint(target)
        if flushed:
            cancelled.set()
        return result

    with (patch.object(C, "_cancelled", threading.Event()) as cancelled,
          patch.object(C, "_flush_to_disk", side_effect=lambda candidate: (flush(candidate), flushed.append(1))),
          patch.object(C, "input_fingerprint", side_effect=last_check)):
        with pytest.raises(C.CancelledError):
            run()
    assert path.read_bytes() == before
    assert not leftovers(path.parent)


@pytest.mark.slow
@pytest.mark.parametrize("operation", OPERATIONS)
def test_cancelled_worker_keeps_the_file_and_removes_the_gain_tools_files(ready, tools, temp_dir, operation):
    path, _ = ready(operation)
    before = path.read_bytes()
    started = temp_dir / "started"
    tool = temp_dir / "slow-gain-tool"
    # mp3rgain writes a sibling temporary file, which a killed process leaves behind.
    tool.write_text(f"#!/bin/sh\nfor last; do :; done\ntouch \"$last.sibling\"\ntouch '{started}'\nexec sleep 30\n")
    tool.chmod(0o755)
    script = f"""
import sys
sys.path.insert(0, {str(Path(C.__file__).parent)!r})
import lufspot_core as C
C.install_signal_handlers()
tools = {{**C.find_tools(), "mp3rgain": {str(tool)!r}}}
C.{'restore_file' if operation == 'restore' else 'process_file'}({str(path)!r}, tools)
"""
    process = subprocess.Popen([sys.executable, "-c", script], env=tools["env"], stderr=subprocess.PIPE)
    try:
        deadline = time.monotonic() + 20
        while not started.exists() and process.poll() is None and time.monotonic() < deadline:
            time.sleep(0.02)
        assert started.exists()
        assert leftovers(temp_dir)
        process.send_signal(signal.SIGTERM)
        process.communicate(timeout=10)
    finally:
        if process.poll() is None:
            process.kill()
            process.communicate()
    assert process.returncode == -signal.SIGTERM
    assert path.read_bytes() == before
    assert not leftovers(temp_dir)


# --- Undo information -------------------------------------------------------

@pytest.mark.parametrize("undo,message", [
    (None, "no undo information"), ("garbage", "damaged"), ("-004", "damaged"),
    ("+000,+000,N", "already at its original level"), ("-004,-002,N", "left and right channels differently"),
])
def test_unusable_undo_information_is_refused(generate_mp3, tools, undo, message):
    path = generate_mp3("song.mp3", duration=1)
    if undo is not None:
        C.process_file(str(path), tools, target_lufs=-25)
        set_undo(path, undo)
    before = path.read_bytes()
    assert C.can_restore(str(path)) is False
    assert_untouched(path, before, C.restore_file(str(path), tools), message)


def test_mp3gain_album_range_does_not_block_a_change(generate_mp3, tools, temp_dir):
    path = generate_mp3("song.mp3", src_filter="volume=2", duration=1)
    original = shutil.copyfile(path, temp_dir / "original.mp3")
    tag = APEv2()
    tag["MP3GAIN_ALBUM_MINMAX"] = "010,200"
    tag["Title"] = "Song"
    tag.save(path)
    row = C.process_file(str(path), tools)
    assert row["status"] in NORMALIZED, row
    assert C.restore_file(str(path), tools)["status"] == "RESTORED"
    assert C._decodes_identically(str(original), str(path), tools)
    assert dict(APEv2(path)) == {"Title": "Song"}


@pytest.mark.parametrize("operation", OPERATIONS)
def test_ape_tag_at_the_start_is_refused_with_the_reason(generate_mp3, tools, operation):
    path = generate_mp3("song.mp3", src_filter="volume=2", duration=1)
    audio = path.read_bytes()
    path.write_bytes(b"")
    tag = APEv2()
    tag["MP3GAIN_UNDO"] = "+003,+003,N"
    tag.save(path)
    path.write_bytes(path.read_bytes() + audio)
    before = path.read_bytes()
    change = C.process_file if operation == "normalize" else C.restore_file
    assert_untouched(path, before, change(str(path), tools), "APE tag is at its start")


def test_normalize_requires_an_undo_tag_in_the_candidate(ready):
    path, run = ready("normalize")
    before = path.read_bytes()
    gain_tool = C._run_gain_tool

    def without_undo(src, dst, arguments, tools):
        gain_tool(src, dst, arguments, tools)
        if arguments[0] == "-g":
            APEv2(dst).delete(dst)

    with patch.object(C, "_run_gain_tool", side_effect=without_undo):
        assert_untouched(path, before, run(), "no usable undo information")


def test_normalize_refuses_a_tag_that_undoes_the_wrong_amount(ready):
    path, run = ready("normalize")
    before = path.read_bytes()
    gain_tool = C._run_gain_tool

    def wrong_undo(src, dst, arguments, tools):
        gain_tool(src, dst, arguments, tools)
        if arguments[0] == "-g":
            set_undo(dst, "-009,-009,N")

    with patch.object(C, "_run_gain_tool", side_effect=wrong_undo):
        assert_untouched(path, before, run(), "no usable undo information")


def test_a_clamped_change_is_not_reversible_despite_its_tag(generate_mp3, tools, temp_dir):
    """mp3rgain reports success for this undo, but the audio does not come back."""
    path = generate_mp3("song.mp3", src_filter="volume=8", duration=1)
    louder, candidate = temp_dir / "louder.mp3", temp_dir / "candidate.mp3"
    C.apply_lossless_gain(str(path), str(louder), 90, tools)
    louder_tag = APEv2(louder)
    louder_tag.delete(louder)
    C.apply_lossless_gain(str(louder), str(candidate), 30, tools)
    assert C.read_undo_steps(str(candidate)) == (-30, -30)
    with pytest.raises(C.ToolError, match="could not be undone later"):
        C._require_reversible(str(louder), str(candidate), 30, str(temp_dir), tools)


def write_tone(path, tools, volume, frequency=60, delay=""):
    subprocess.run([tools["ffmpeg"], "-v", "error", "-f", "lavfi", "-i",
                    f"aevalsrc=0.5*sin(2*PI*{frequency}*t)|0.5*sin(2*PI*{frequency}*t):s=44100:d=3",
                    "-af", f"volume={volume}{delay}", "-c:a", "libmp3lame", "-b:a", "320k", str(path)], check=True)


@pytest.mark.parametrize("volume,target,delay", [
    (6, -5, ""), (6, -5, ",adelay=1000:all=1"), (0.003, -14, ""),
], ids=["loud", "loud-after-silence", "quiet"])
def test_decoder_rounding_does_not_block_a_correct_change(tools, temp_dir, volume, target, delay):
    path, changed = temp_dir / "song.mp3", temp_dir / "changed.mp3"
    write_tone(path, tools, volume, delay=delay)
    original = path.read_bytes()
    row = C.process_file(str(path), tools, target_lufs=target)
    assert row["status"] in NORMALIZED, row
    changed.write_bytes(path.read_bytes())
    assert C.restore_file(str(path), tools)["status"] == "RESTORED"
    assert path.read_bytes() == original
    # The strict comparison alone would have refused this change.
    assert C.no_reencode_detected(str(path), str(changed), float(row["actual_mp3_gain_db"]), tools) is False


def test_normalize_refuses_a_quiet_reencode_that_sounds_the_same(tools, temp_dir):
    path = temp_dir / "song.mp3"
    write_tone(path, tools, 0.003)
    before = path.read_bytes()
    gain_tool = C._run_gain_tool

    def reencode(src, dst, arguments, tools):
        if arguments[0] == "-g":
            subprocess.run([tools["ffmpeg"], "-v", "error", "-y", "-i", src, "-c:a", "libmp3lame",
                            "-b:a", "320k", dst + ".new.mp3"], check=True)
            src = dst + ".new.mp3"
        gain_tool(src, dst, arguments, tools)

    with patch.object(C, "_run_gain_tool", side_effect=reencode):
        assert_untouched(path, before, C.process_file(str(path), tools, target_lufs=-30), "could not be undone later")


def test_normalize_keeps_an_earlier_gain_history(generate_mp3, tools, temp_dir):
    original = generate_mp3("original.mp3", src_filter="volume=2", duration=1)
    path = temp_dir / "song.mp3"
    C.apply_lossless_gain(str(original), str(path), 3, tools)
    row = C.process_file(str(path), tools)
    assert row["status"] in NORMALIZED, row
    assert C.restore_file(str(path), tools)["status"] == "RESTORED"
    assert path.read_bytes() == original.read_bytes()


def test_normalize_refuses_a_history_that_restore_could_not_undo(generate_mp3, tools, temp_dir):
    path = generate_mp3("song.mp3", src_filter="volume=2", duration=1)
    changed = temp_dir / "changed.mp3"
    C.apply_lossless_gain(str(path), str(changed), 1, tools)
    set_undo(changed, "-003,-001,N")
    before = changed.read_bytes()
    assert_untouched(changed, before, C.process_file(str(changed), tools, target_lufs=-25), "could not restore this file later")


# --- Collection -------------------------------------------------------------

def test_collection_ignores_temporary_folders_but_not_former_output_folders(tmp_path):
    names = ["song.mp3", "LUFSpot Normalized Audio/copy.mp3", "Normalized Audio/older.mp3",
             "tmpabc.lufspot_tmp/candidate.mp3", "stale.lufspot_tmp"]
    for name in names:
        (tmp_path / name).parent.mkdir(exist_ok=True)
        (tmp_path / name).touch()
    found = C._collect_items([str(tmp_path), str(tmp_path / names[3])])
    assert sorted(os.path.relpath(path, tmp_path) for path in found) == sorted(names[:3])


def test_restore_rows_have_no_target(tmp_path):
    path = tmp_path / "notes.txt"
    path.touch()
    rows = C.restore_paths([str(path)], {})
    assert [(row["status"], row["target_lufs"]) for row in rows] == [("SKIPPED_NOT_MP3", "")]


def test_restored_files_have_their_own_summary():
    rows = [{**C._blank_row(name, None), "status": status} for name, status in
            [("/a.mp3", "RESTORED"), ("/b.mp3", "RESTORED"), ("/c.mp3", "FAILED")]]
    counts, summary = C.summarize(rows)
    assert counts["RESTORED"] == 2
    assert summary == "3 files processed — 2 restored — 1 failed"


def test_preview_reports_whether_a_file_can_be_restored(generate_mp3, tools, temp_dir):
    path = generate_mp3("song.mp3", src_filter="volume=2", duration=1)
    assert C.preview_file(str(path), tools)["can_restore"] is False
    changed = temp_dir / "changed.mp3"
    C.apply_lossless_gain(str(path), str(changed), 1, tools)
    shutil.move(changed, path)
    assert C.preview_file(str(path), tools)["can_restore"] is True


def test_exact_comparison_scales_its_deadline_with_the_track(tools):
    """A fixed deadline would refuse long tracks on a slow Mac."""
    durations = []

    def decode(path, tools, duration=None):
        durations.append(duration)
        yield b"\0" * 4

    with patch.object(C, "_get_sample_rate", return_value=44100), patch.object(C, "_decode_raw_stream", side_effect=decode):
        assert C._decodes_identically("a", "b", tools, 7200)
    assert durations == [7200, 7200]


@pytest.mark.parametrize("edit,expected", [("volume=0.2", NORMALIZED), ("damage", {"FAILED"})])
def test_a_file_changed_after_analysis_never_gets_its_earlier_plan(generate_mp3, tools, temp_dir, edit, expected):
    # The app keeps plans while tracks are added and removed, so time can pass before Normalize.
    kept = generate_mp3("kept.mp3", src_filter="volume=0.4", duration=1)
    changed = generate_mp3("changed.mp3", src_filter="volume=8", duration=1)
    planned = {row["input_path"]: row for row in C.preview_paths([str(kept), str(changed)], tools)}
    assert float(planned[str(changed)]["actual_mp3_gain_db"]) < 0
    cache = {path: row["_analysis_cache_entry"] for path, row in planned.items()}
    if edit == "damage":
        changed.write_bytes(b"not audio")
    else:
        shutil.copyfile(generate_mp3("edit.mp3", src_filter=edit, duration=1), changed)
    edited = changed.read_bytes()

    with patch.object(C, "analyze", wraps=C.analyze) as analyze:
        rows = {row["input_path"]: row for row in C.process_paths(
            [str(kept), str(changed)], tools, analysis_cache=cache)}
    # Verification measures candidates too, so look only at the inputs.
    measured = [call.args[0] for call in analyze.call_args_list]
    assert str(kept) not in measured and str(changed) in measured
    assert rows[str(kept)]["actual_mp3_gain_db"] == planned[str(kept)]["actual_mp3_gain_db"]
    row = rows[str(changed)]
    assert row["status"] in expected, row
    if edit == "damage":
        assert changed.read_bytes() == edited
    else:
        assert float(row["actual_mp3_gain_db"]) > 0
        assert abs(float(row["resulting_lufs"]) - C.TARGET_LUFS) <= 0.8
    assert not leftovers(temp_dir)
