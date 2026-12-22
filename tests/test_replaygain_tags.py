"""ReplayGain tags must follow a gain change without disturbing other data."""

import shutil
import subprocess
from unittest.mock import patch

import lufspot_core as C
import pytest
from mutagen._util import insert_bytes
from mutagen.apev2 import APEv2
from mutagen.id3 import APIC, COMM, ID3, RVA2, TIT2, TXXX
from mutagen.id3._util import BitPaddedInt, unsynch

VALUES = {
    "REPLAYGAIN_TRACK_GAIN": "-3.00 dB",
    "REPLAYGAIN_TRACK_PEAK": "0.900000",
    "REPLAYGAIN_ALBUM_GAIN": "+2.50 dB",
    "REPLAYGAIN_ALBUM_PEAK": "0.988553",
    "REPLAYGAIN_REFERENCE_LOUDNESS": "89.0 dB",
}
BOOSTED = {
    "REPLAYGAIN_TRACK_GAIN": "-9.02 dB",
    "REPLAYGAIN_TRACK_PEAK": "1.800000",
    "REPLAYGAIN_ALBUM_GAIN": "-3.52 dB",
    "REPLAYGAIN_ALBUM_PEAK": "1.977106",
    "REPLAYGAIN_REFERENCE_LOUDNESS": "89.0 dB",
}
AUDIO = b"\xff\xfb\x90\x00" + bytes(range(256)) * 8
ID3V1 = b"TAG" + b"Title".ljust(125, b"\0")
UNKNOWN = b"XYZW\x00\x00\x00\x04\x00\x00\x01\x02\x03\x04"


def frame(version, name, payload, flags=b"\0\0"):
    if version == 2:
        return name + len(payload).to_bytes(3, "big") + payload
    size = BitPaddedInt.to_str(len(payload)) if version == 4 else len(payload).to_bytes(4, "big")
    return name + size + flags + payload


def tag(version, body, flags=0):
    return b"ID3" + bytes([version, 0, flags]) + BitPaddedInt.to_str(len(body)) + body


def txxx(version, desc, text, **kwargs):
    return frame(version, b"TXX" if version == 2 else b"TXXX",
                 b"\0" + desc.encode() + b"\0" + text.encode(), **kwargs)


def texts(path):
    return {item.desc: item.text for item in ID3(path).getall("TXXX")}


def adjust(tmp_path, content, steps=4):
    """Adjust a copy, as if mp3rgain had changed only the audio."""
    original, candidate = tmp_path / "original.mp3", tmp_path / "candidate.mp3"
    original.write_bytes(content)
    candidate.write_bytes(content)
    C.adjust_replaygain_tags(str(original), str(candidate), steps)
    assert original.read_bytes() == content
    return original, candidate


@pytest.mark.parametrize("name,before,steps,after", [
    ("replaygain_track_gain", "-3.00 dB", 4, "-9.02 dB"),
    ("REPLAYGAIN_ALBUM_GAIN", "-3.00 dB", -3, "+1.52 dB"),
    ("replaygain_track_gain", "8.25 dB", 1, "6.74 dB"),
    ("replaygain_track_gain", "+8.25", 1, "+6.74"),
    ("replaygain_track_gain", " -3.000000DB ", 4, " -9.020600DB "),
    ("replaygain_track_gain", "-3 dB", 4, "-9.0 dB"),
    ("replaygain_track_gain", "+6.02 dB", 4, "+0.00 dB"),
    ("replaygain_track_peak", "0.900000", 4, "1.800000"),
    ("replaygain_album_peak", "0.988553", -4, "0.4942765"),
    ("replaygain_track_peak", "1", 1, "1.19"),
    ("replaygain_track_peak", "0.000000", 4, "0.000000"),
    ("replaygain_track_gain", "-3 dB", 0, "-3 dB"),
])
def test_value_keeps_its_style(name, before, steps, after):
    assert C._adjust_replaygain_text(name, before, steps) == after
    assert C._replaygain_text_matches(name, before, after, steps)


@pytest.mark.parametrize("name,text", [
    ("replaygain_track_gain", "loud"), ("replaygain_track_gain", ""),
    ("replaygain_track_gain", "-3,00 dB"), ("replaygain_track_gain", "nan dB"),
    ("replaygain_track_gain", "1e3 dB"), ("replaygain_track_peak", "-0.5"),
    ("replaygain_track_peak", "0.9 dB"),
])
def test_unreadable_value_is_unchanged(name, text):
    assert C._adjust_replaygain_text(name, text, 4) == text


@pytest.mark.parametrize("steps", [s for s in range(-C.MAX_STEPS, C.MAX_STEPS + 1) if s])
def test_opposite_steps_restore_the_original_text(steps):
    cases = [("replaygain_track_gain", f"{n / 100:+.2f} dB") for n in range(-1500, 1500, 7) if n]
    cases += [("replaygain_track_peak", f"{n / 1000003:.6f}") for n in range(1, 1500000, 7919)]
    for name, text in cases:
        changed = C._adjust_replaygain_text(name, text, steps)
        assert C._replaygain_text_matches(name, text, changed, steps), (text, changed)
        assert C._adjust_replaygain_text(name, changed, -steps) == text, (text, changed)


@pytest.mark.parametrize("lowercase", [False, True])
@pytest.mark.parametrize("encoding", [0, 1, 2, 3])
@pytest.mark.parametrize("version", [3, 4])
def test_only_replaygain_frames_change(tmp_path, version, encoding, lowercase):
    def case(name):
        return name.lower() if lowercase else name

    path = tmp_path / "source.mp3"
    path.write_bytes(AUDIO + ID3V1)
    tags = ID3()
    tags.add(TIT2(encoding=3 if version == 4 else 1, text="Title"))
    tags.add(APIC(encoding=0, mime="image/jpeg", type=3, desc="cover", data=b"\xff\xd8artwork" * 40))
    tags.add(COMM(encoding=0, lang="eng", desc="iTunNORM", text=" 00000318" * 10))
    tags.add(RVA2(desc="track", channel=1, gain=-3, peak=0.5))
    for name, text in VALUES.items():
        tags.add(TXXX(encoding=encoding, desc=case(name), text=text))
    tags.save(path, v2_version=version)
    content = bytearray(path.read_bytes())
    # Put an unknown frame in the padding after the known frames.
    offset = content.index(bytes(64))
    offset += next(i for i in range(10) if content[offset + i:].startswith(bytes(40)))
    end = 10 + BitPaddedInt(bytes(content[6:10]))
    body = bytes(content[10:end]).rstrip(b"\0") + (b"\0\0" if encoding in (1, 2) else b"\0")
    content[10:end] = (body + UNKNOWN).ljust(end - 10, b"\0")

    original, candidate = adjust(tmp_path, bytes(content))
    assert texts(candidate) == {case(name): [text] for name, text in BOOSTED.items()}
    result = candidate.read_bytes()
    assert len(result) == len(content)
    assert result[:10] == content[:10] and result[end:] == content[end:]
    assert UNKNOWN in result
    assert C._compare_id3_frames(str(original), str(candidate), 4) == (True, [], [])
    assert not C._compare_id3_frames(str(original), str(candidate), 3)[0]
    assert not C._compare_id3_frames(str(original), str(original), 4)[0]

    # Reversing the change restores the whole file.
    shutil.copyfile(candidate, tmp_path / "restored.mp3")
    C.adjust_replaygain_tags(str(candidate), str(tmp_path / "restored.mp3"), -4)
    assert (tmp_path / "restored.mp3").read_bytes() == content


def test_id3v22_tag_stays_v22(tmp_path):
    body = (frame(2, b"TT2", b"\0Title") + txxx(2, "replaygain_track_gain", "-3.00 dB")
            + frame(2, b"PIC", b"\0JPG\x03\0\xff\xd8art") + frame(2, b"XYZ", b"\1\2\3"))
    content = tag(2, body + bytes(20)) + AUDIO
    original, candidate = adjust(tmp_path, content)
    assert candidate.read_bytes() == content.replace(b"-3.00 dB", b"-9.02 dB")
    assert ID3(candidate).version == (2, 2, 0)
    assert C._compare_id3_frames(str(original), str(candidate), 4)[0]


@pytest.mark.parametrize("version", [2, 3, 4])
@pytest.mark.parametrize("padding", [0, 1, 200])
def test_longer_value_uses_padding_before_moving_audio(tmp_path, version, padding):
    content = tag(version, txxx(version, "replaygain_track_gain", "-3.00 dB")
                  + txxx(version, "replaygain_album_gain", "-7.00 dB") + bytes(padding)) + AUDIO
    original, candidate = adjust(tmp_path, content, 8)
    result = candidate.read_bytes()
    assert texts(candidate) == {"replaygain_track_gain": ["-15.04 dB"], "replaygain_album_gain": ["-19.04 dB"]}
    assert len(result) == len(content) + max(0, 2 - padding)
    assert result.endswith(AUDIO)
    assert C._compare_id3_frames(str(original), str(candidate), 8)[0]


def test_several_values_in_one_frame(tmp_path):
    content = tag(4, txxx(4, "Replaygain_Track_Gain", "-3.00 dB\0junk\0+1.00 dB") + bytes(20)) + AUDIO
    original, candidate = adjust(tmp_path, content)
    assert texts(candidate) == {"Replaygain_Track_Gain": ["-9.02 dB", "junk", "-5.02 dB"]}
    assert C._compare_id3_frames(str(original), str(candidate), 4)[0]
    assert len(C._replaygain_warnings(str(original), str(candidate))) == 1


def test_unsynchronised_tags(tmp_path):
    payload = b"\1" + "replaygain_track_gain".encode("utf-16") + b"\0\0" + "-3.00 dB".encode("utf-16")
    whole = tag(3, unsynch.encode(frame(3, b"TXXX", payload) + bytes(20)), 0x80)
    encoded = unsynch.encode(payload)
    framed = tag(4, frame(4, b"TXXX", BitPaddedInt.to_str(len(payload)) + encoded, b"\0\x03") + bytes(20))
    # The flag can be set although the data was never encoded.
    raw = tag(4, frame(4, b"TXXX", payload, b"\0\x02") + bytes(20))
    for head in (whole, framed, raw):
        original, candidate = adjust(tmp_path, head + AUDIO)
        assert texts(candidate) == {"replaygain_track_gain": ["-9.02 dB"]}
        assert candidate.read_bytes().endswith(AUDIO)
        assert len(candidate.read_bytes()) == len(head + AUDIO)
        assert C._compare_id3_frames(str(original), str(candidate), 4)[0]


@pytest.mark.parametrize("encoding", [1, 2])
def test_utf16_text_with_a_single_nul_byte_at_the_end(tmp_path, encoding):
    codec = "utf-16" if encoding == 1 else "utf-16-be"
    payload = bytes([encoding]) + "replaygain_track_gain\0".encode(codec) + "-3.00 dB".encode(codec) + b"\0"
    original, candidate = adjust(tmp_path, tag(3, frame(3, b"TXXX", payload) + bytes(20)) + AUDIO)
    assert texts(candidate) == {"replaygain_track_gain": ["-9.02 dB"]}
    assert C._compare_id3_frames(str(original), str(candidate), 4)[0]


def test_utf8_byte_order_mark_is_an_unreadable_value(tmp_path):
    content = tag(4, txxx(4, "replaygain_track_gain", "\ufeff-3.00 dB") + bytes(20)) + AUDIO
    content = content.replace(b"\0replaygain", b"\3replaygain")
    original, candidate = adjust(tmp_path, content)
    assert candidate.read_bytes() == content
    assert C._compare_id3_frames(str(original), str(candidate), 4)[0]
    assert C._replaygain_warnings(str(original), str(candidate))


def test_ape_value_only_mp3rgain_can_read_is_kept_without_a_warning(tmp_path):
    original, candidate = tmp_path / "original.mp3", tmp_path / "candidate.mp3"
    for path, text in ((original, "1e1 dB"), (candidate, "+3.979400 dB")):
        path.write_bytes(tag(3, txxx(3, "replaygain_track_gain", "-3.00 dB") + bytes(20)) + AUDIO)
        ape = APEv2()
        ape["REPLAYGAIN_TRACK_GAIN"] = text
        ape.save(path)
    C.adjust_replaygain_tags(str(original), str(candidate), 4)
    assert str(APEv2(candidate)["REPLAYGAIN_TRACK_GAIN"]) == "+3.979400 dB"
    assert C._compare_id3_frames(str(original), str(candidate), 4)[0]
    assert C._replaygain_warnings(str(original), str(candidate)) == []


def test_unsupported_layouts_fail_without_partial_output(tmp_path):
    body = txxx(4, "replaygain_track_gain", "-3.00 dB")
    footer = tag(4, body, 0x10)
    footer += b"3DI" + footer[3:10]
    checksum = tag(3, b"\0\0\0\x0a\x80\0\0\0\0\0\1\2\3\4" + txxx(3, "replaygain_track_gain", "-3.00 dB"), 0x40)
    for head in (footer, checksum):
        with pytest.raises(C.ToolError, match="unsupported ID3 layout"):
            adjust(tmp_path, head + AUDIO)


def test_extended_header_without_checksum(tmp_path):
    content = tag(3, b"\0\0\0\6\0\0\0\0\0\0" + txxx(3, "replaygain_track_gain", "-3.00 dB"), 0x40) + AUDIO
    _, candidate = adjust(tmp_path, content)
    assert candidate.read_bytes() == content.replace(b"-3.00 dB", b"-9.02 dB")


@pytest.mark.parametrize("already_adjusted", [False, True])
def test_ape_values_are_adjusted_exactly_once(tmp_path, already_adjusted):
    original, candidate = tmp_path / "original.mp3", tmp_path / "candidate.mp3"
    original.write_bytes(tag(3, txxx(3, "replaygain_track_gain", "-3.00 dB") + bytes(20)) + AUDIO)
    ape = APEv2()
    ape["REPLAYGAIN_TRACK_GAIN"] = "-3.00 dB"
    ape["Cover Art (Front)"] = b"cover.jpg\0\1\2"
    ape.save(original)
    shutil.copyfile(original, candidate)
    ape["MP3GAIN_UNDO"] = "-004,-004,N"
    if already_adjusted:
        ape["REPLAYGAIN_TRACK_GAIN"] = "-9.020600 dB"
    ape.save(candidate)
    for path in (original, candidate):
        with path.open("ab") as stream:
            stream.write(ID3V1)
    C.adjust_replaygain_tags(str(original), str(candidate), 4)
    result = APEv2(candidate)
    assert str(result["REPLAYGAIN_TRACK_GAIN"]) == "-9.02 dB"
    assert str(result["MP3GAIN_UNDO"]) == "-004,-004,N"
    assert candidate.read_bytes().endswith(ID3V1)
    assert C._compare_id3_frames(str(original), str(candidate), 4) == (True, [], [])


def test_id3_tag_rewritten_by_the_gain_tool_is_rebuilt_from_the_source(tmp_path):
    """Some mp3rgain versions adjust ID3 values and convert the tag to v2.4."""
    original, candidate = tmp_path / "original.mp3", tmp_path / "candidate.mp3"
    content = (tag(2, txxx(2, "replaygain_track_gain", "-3.00 dB") + frame(2, b"XYZ", b"\1\2") + bytes(9))
               + bytes(7) + AUDIO)
    original.write_bytes(content)
    for padding in (0, 500):
        candidate.write_bytes(tag(4, txxx(4, "replaygain_track_gain", "-9.020600 dB") + bytes(padding)) + AUDIO)
        C.adjust_replaygain_tags(str(original), str(candidate), 4)
        assert candidate.read_bytes() == content.replace(b"-3.00 dB", b"-9.02 dB")


@pytest.mark.parametrize("text,after", [("1e1 dB", "+3.979400 dB"), ("loud", "loud")])
def test_verification_accepts_ape_values_only_mp3rgain_can_read(text, after):
    assert C._replaygain_text_matches("replaygain_track_gain", text, after, 4)
    assert not C._replaygain_text_matches("replaygain_track_gain", text, "-1.00 dB", 4)


@pytest.mark.parametrize("change", ["value", "missing", "added", "case", "reference", "version", "encoding"])
def test_verification_rejects_other_replaygain_changes(tmp_path, change):
    content = tag(3, txxx(3, "replaygain_track_gain", "-3.00 dB")
                  + txxx(3, "replaygain_reference_loudness", "89.0 dB") + bytes(20)) + AUDIO
    original, candidate = adjust(tmp_path, content)
    tags = ID3(candidate)
    item = tags["TXXX:replaygain_track_gain"]
    if change == "value":
        item.text = ["-9.04 dB"]
    elif change == "missing":
        del tags["TXXX:replaygain_track_gain"]
    elif change == "added":
        tags.add(TXXX(encoding=0, desc="replaygain_track_peak", text="1.0"))
    elif change == "case":
        del tags["TXXX:replaygain_track_gain"]
        tags.add(TXXX(encoding=0, desc="REPLAYGAIN_TRACK_GAIN", text="-9.02 dB"))
    elif change == "reference":
        tags["TXXX:replaygain_reference_loudness"].text = ["83.0 dB"]
    elif change == "encoding":
        item.encoding = 1
    tags.save(candidate, v2_version=4 if change == "version" else 3)
    assert not C._compare_id3_frames(str(original), str(candidate), 4)[0]


@pytest.mark.parametrize("already_adjusted", [False, True])
@pytest.mark.parametrize("id3v1", [b"", ID3V1], ids=["no_id3v1", "id3v1"])
@pytest.mark.parametrize("head", [b"", tag(3, frame(3, b"TIT2", b"\0Title") + bytes(20))], ids=["no_id3v2", "id3v2"])
def test_ape_only_values_are_adjusted_exactly_once(tmp_path, head, id3v1, already_adjusted):
    original, candidate = tmp_path / "original.mp3", tmp_path / "candidate.mp3"
    for path, values in ((original, VALUES), (candidate, BOOSTED if already_adjusted else VALUES)):
        path.write_bytes(head + AUDIO)
        ape = APEv2()
        ape.update(values)
        ape["Cover Art (Front)"] = b"cover.jpg\0\1\2"
        if already_adjusted and path == candidate:
            ape["REPLAYGAIN_TRACK_GAIN"] = "-9.020600 dB"
        ape.save(path)
        with path.open("ab") as stream:
            stream.write(id3v1)
    if not already_adjusted:
        assert not C._compare_id3_frames(str(original), str(candidate), 4)[0]
    C.adjust_replaygain_tags(str(original), str(candidate), 4)
    assert {name: str(APEv2(candidate)[name]) for name in BOOSTED} == BOOSTED
    assert candidate.read_bytes().startswith(head + AUDIO)
    assert candidate.read_bytes().endswith(id3v1)
    assert C._compare_id3_frames(str(original), str(candidate), 4) == (True, [], [])
    assert not C._compare_id3_frames(str(original), str(candidate), 8)[0]


def test_files_without_replaygain_are_not_opened_for_writing(tmp_path):
    content = tag(3, frame(3, b"TIT2", b"\0Title") + bytes(20)) + AUDIO
    path = tmp_path / "source.mp3"
    path.write_bytes(content)
    ape = APEv2()
    ape["REPLAYGAIN_REFERENCE_LOUDNESS"] = "89.0 dB"
    ape.save(path)
    with patch.object(C, "_adjust_id3_replaygain") as id3, patch.object(C, "_edit_ape_items") as other:
        adjust(tmp_path, path.read_bytes())
    id3.assert_not_called()
    other.assert_not_called()


# ---------------------------------------------------------------------------
# Real tools
# ---------------------------------------------------------------------------


def audio_bytes(path):
    """Return the MP3 frames between the ID3v2 and trailing tags."""
    data = path.read_bytes()
    if data.startswith(b"ID3"):
        data = data[10 + BitPaddedInt(data[6:10]):]
    return data.partition(b"APETAGEX")[0]


def normalize(source, target, tools):
    """Normalize a copy in place, so the source stays available for comparison."""
    shutil.copyfile(source, target)
    return C.process_file(str(target), tools)


@pytest.fixture
def make_source(tools, tmp_path):
    cover = subprocess.run([tools["ffmpeg"], "-v", "error", "-f", "lavfi", "-i", "color=red:size=16x16",
                            "-frames:v", "1", "-f", "mjpeg", "-"], check=True, capture_output=True).stdout

    def make(version=3, amplitude=0.05, id3=VALUES, ape=None, padding=200, encoder=("-b:a", "192k"),
             end=""):
        path = tmp_path / "source.mp3"
        subprocess.run([tools["ffmpeg"], "-y", "-v", "error", "-f", "lavfi", "-i",
                        f"anoisesrc=amplitude={amplitude}:duration=2:seed=2", "-c:a", "libmp3lame",
                        *encoder, "-id3v2_version", "0", "-map_metadata", "-1", str(path)], check=True)
        if ape:
            tags = APEv2()
            tags.update(ape)
            tags.save(path)
        art = (b"\0JPG\x03\0" if version == 2 else b"\0image/jpeg\0\x03\0") + cover
        body = frame(version, b"PIC" if version == 2 else b"APIC", art)
        body += b"".join(txxx(version, name, text + end) for name, text in (id3 or {}).items())
        body += frame(version, b"XYZ" if version == 2 else b"XYZW", b"\1\2\3") + bytes(padding)
        head = tag(version, body)
        with path.open("r+b") as stream:
            insert_bytes(stream, len(head), 0)
            stream.seek(0)
            stream.write(head)
        return path
    return make


@pytest.mark.integration
@pytest.mark.parametrize("version", [2, 3, 4])
@pytest.mark.parametrize("amplitude", [0.05, 0.9])
@pytest.mark.parametrize("end", ["", "\0"])  # mp3rgain 3.20 reads only values without a terminator.
def test_normalized_copy_keeps_replaygain_playback_level(tools, tmp_path, make_source, version, amplitude, end):
    source, result = make_source(version, amplitude, end=end), tmp_path / "result.mp3"
    before = source.read_bytes()
    row = normalize(source, result, tools)
    assert row["status"] in {"NORMALIZED", "CAP_NORMALIZED"}, row
    assert row["warnings"] == ""
    assert C.restore_file(str(shutil.copyfile(result, tmp_path / "restored.mp3")), tools)["status"] == "RESTORED"
    assert (tmp_path / "restored.mp3").read_bytes() == before
    steps = round(float(row["actual_mp3_gain_db"]) / C.STEP_DB)
    assert (steps > 0) is (amplitude == 0.05)
    after = texts(result)
    for name in ("REPLAYGAIN_TRACK_GAIN", "REPLAYGAIN_ALBUM_GAIN"):
        change = float(after[name][0].split()[0]) - float(VALUES[name].split()[0])
        assert change == pytest.approx(-steps * C.EXACT_STEP_DB, abs=0.0051)
    for name in ("REPLAYGAIN_TRACK_PEAK", "REPLAYGAIN_ALBUM_PEAK"):
        assert float(after[name][0]) == pytest.approx(float(VALUES[name]) * 2 ** (steps / 4), abs=1e-6)
    assert after["REPLAYGAIN_REFERENCE_LOUDNESS"] == ["89.0 dB"]
    assert ID3(result).version == (2, version, 0)


@pytest.mark.integration
def test_ape_and_id3_agree_after_real_gain(tools, tmp_path, make_source):
    ape = {name: VALUES[name] for name in ("REPLAYGAIN_TRACK_GAIN", "REPLAYGAIN_ALBUM_PEAK")}
    source, result = make_source(ape=ape), tmp_path / "result.mp3"
    row = normalize(source, result, tools)
    assert row["status"] in {"NORMALIZED", "CAP_NORMALIZED"}, row
    assert row["warnings"] == ""
    after = texts(result)
    for name in ape:
        value = float(str(APEv2(result)[name]).split()[0])
        assert value == pytest.approx(float(after[name][0].split()[0]), abs=0.0051)
        assert value != pytest.approx(float(VALUES[name].split()[0]), abs=0.1)


@pytest.mark.integration
@pytest.mark.parametrize("amplitude", [0.05, 0.9])
def test_ape_only_file_keeps_replaygain_playback_level(tools, tmp_path, make_source, amplitude):
    source, result = make_source(amplitude=amplitude, id3=None, ape=VALUES), tmp_path / "result.mp3"
    before = source.read_bytes()
    row = normalize(source, result, tools)
    assert row["status"] in {"NORMALIZED", "CAP_NORMALIZED"}, row
    assert row["warnings"] == ""
    assert C.restore_file(str(shutil.copyfile(result, tmp_path / "restored.mp3")), tools)["status"] == "RESTORED"
    assert (tmp_path / "restored.mp3").read_bytes() == before
    steps = round(float(row["actual_mp3_gain_db"]) / C.STEP_DB)
    assert (steps > 0) is (amplitude == 0.05)
    after = {name: str(APEv2(result)[name]) for name in VALUES}
    for name in ("REPLAYGAIN_TRACK_GAIN", "REPLAYGAIN_ALBUM_GAIN"):
        change = float(after[name].split()[0]) - float(VALUES[name].split()[0])
        assert change == pytest.approx(-steps * C.EXACT_STEP_DB, abs=0.0051)
    for name in ("REPLAYGAIN_TRACK_PEAK", "REPLAYGAIN_ALBUM_PEAK"):
        assert float(after[name]) == pytest.approx(float(VALUES[name]) * 2 ** (steps / 4), abs=1e-6)
    assert after["REPLAYGAIN_REFERENCE_LOUDNESS"] == "89.0 dB"
    # The opposite gain brings back the original text.
    restored = tmp_path / "restored.mp3"
    C.apply_lossless_gain(str(result), str(restored), -steps, tools)
    assert {name: str(APEv2(restored)[name]) for name in VALUES} == VALUES


@pytest.mark.integration
def test_unreadable_value_warns_without_failing(tools, tmp_path, make_source):
    source = make_source(id3={"replaygain_track_gain": "loud", "replaygain_track_peak": "0.500000"})
    row = normalize(source, tmp_path / "result.mp3", tools)
    assert row["status"] in {"NORMALIZED", "CAP_NORMALIZED"}, row
    assert row["warnings"] == "Some ReplayGain values could not be adjusted and were left unchanged."
    after = texts(tmp_path / "result.mp3")
    assert after["replaygain_track_gain"] == ["loud"]
    assert after["replaygain_track_peak"] != ["0.500000"]


@pytest.mark.integration
@pytest.mark.parametrize("encoder", [("-b:a", "192k"), ("-q:a", "4", "-write_xing", "0")])
def test_tag_growth_without_padding_passes_verification(tools, tmp_path, make_source, encoder):
    source = make_source(id3={"replaygain_track_gain": "-3.00 dB", "replaygain_album_gain": "-4.00 dB"},
                         padding=0, encoder=encoder)
    result = tmp_path / "result.mp3"
    row = normalize(source, result, tools)
    assert row["status"] in {"NORMALIZED", "CAP_NORMALIZED"}, row
    assert len(texts(result)["replaygain_track_gain"][0]) > len("-3.00 dB")


@pytest.mark.integration
@pytest.mark.parametrize("ape", [None, {"REPLAYGAIN_REFERENCE_LOUDNESS": "89.0 dB"}])
def test_output_without_replaygain_is_plain_mp3rgain_output(tools, tmp_path, make_source, ape):
    source = make_source(id3={"replaygain_reference_loudness": "89.0 dB"}, ape=ape)
    expected, result = tmp_path / "expected.mp3", tmp_path / "result.mp3"
    shutil.copyfile(source, expected)
    subprocess.run([tools["mp3rgain"], "-g", "4", "-p", str(expected)], check=True, capture_output=True)
    C.apply_lossless_gain(str(source), str(result), 4, tools)
    assert result.read_bytes() == expected.read_bytes()


@pytest.mark.integration
@pytest.mark.parametrize("ape", [None, {**VALUES, "Title": "Song"}, {"Title": "Song"}], ids=["none", "values", "other"])
@pytest.mark.parametrize("id3v1", [b"", ID3V1], ids=["no_id3v1", "id3v1"])
def test_restore_keeps_every_byte_of_the_original(tools, tmp_path, make_source, ape, id3v1):
    source, result = make_source(ape=ape), tmp_path / "result.mp3"
    source.write_bytes(source.read_bytes() + id3v1)
    row = normalize(source, result, tools)
    assert row["status"] in {"NORMALIZED", "CAP_NORMALIZED"}, row
    assert texts(result) != texts(source)
    row = C.restore_file(str(result), tools)
    assert row["status"] == "RESTORED", row
    assert result.read_bytes() == source.read_bytes()


@pytest.mark.integration
def test_restore_after_two_changes_returns_audio_and_values(tools, tmp_path, make_source):
    source, result = make_source(ape=VALUES), tmp_path / "result.mp3"
    shutil.copyfile(source, result)
    for target in (-20, -12):
        row = C.process_file(str(result), tools, target_lufs=target)
        assert row["status"] in {"NORMALIZED", "CAP_NORMALIZED"}, row
    assert C.restore_file(str(result), tools)["status"] == "RESTORED"
    assert audio_bytes(result) == audio_bytes(source)
    # Rounding twice can leave an extra decimal in a peak.
    for name, text in VALUES.items():
        for restored in (texts(result)[name][0], str(APEv2(result)[name])):
            assert float(restored.split()[0]) == pytest.approx(float(text.split()[0]), abs=1e-6)


def other_tool(path, tools, steps=3):
    subprocess.run([tools["mp3rgain"], "-g", str(steps), str(path)], check=True, capture_output=True)


@pytest.mark.integration
@pytest.mark.parametrize("normalized", [False, True], ids=["other_tool_only", "then_normalized"])
@pytest.mark.parametrize("end", ["", "\0"])  # mp3rgain 3.20 adjusts only values without a terminator.
def test_restore_reverses_only_the_id3_changes_that_were_made(tools, tmp_path, make_source, normalized, end):
    source, result = make_source(end=end), tmp_path / "result.mp3"
    shutil.copyfile(source, result)
    other_tool(result, tools)
    adjusted = texts(result) != texts(source)
    assert not (adjusted and end)
    if normalized:
        before = texts(result)
        row = C.process_file(str(result), tools)
        assert row["status"] in {"NORMALIZED", "CAP_NORMALIZED"}, row
        assert texts(result) != before
    row = C.restore_file(str(result), tools)
    assert row["status"] == "RESTORED", row
    if adjusted:  # The other tool changed how the values are written.
        for name, text in VALUES.items():
            value = texts(result)[name][0]
            assert float(value.split()[0]) == pytest.approx(float(text.split()[0]), abs=2e-6)
        assert audio_bytes(result) == audio_bytes(source)
    else:
        assert result.read_bytes() == source.read_bytes()


@pytest.mark.integration
def test_restore_reverses_ape_changes_without_a_record(tools, tmp_path, make_source):
    """MP3Gain and mp3rgain 3.20 keep APE values in step but leave no record."""
    source, result = make_source(id3=None, ape=VALUES), tmp_path / "result.mp3"
    C.apply_lossless_gain(str(source), str(result), 3, tools)
    assert C.read_replaygain_record(str(result)) == 0
    assert C.restore_file(str(result), tools)["status"] == "RESTORED"
    assert result.read_bytes() == source.read_bytes()


@pytest.mark.integration
def test_changes_are_recorded_only_for_replaygain_values_in_id3(tools, tmp_path, make_source):
    source, result = make_source(), tmp_path / "result.mp3"
    shutil.copyfile(source, result)
    total = 0
    for target in (-20, -12):
        row = C.process_file(str(result), tools, target_lufs=target)
        assert row["status"] in {"NORMALIZED", "CAP_NORMALIZED"}, row
        total += round(float(row["actual_mp3_gain_db"]) / 1.5)
        assert C.read_replaygain_record(str(result)) == total != 0
    normalize(make_source(id3=None, ape=VALUES), result, tools)
    assert C.REPLAYGAIN_RECORD_TAG not in APEv2(result)


@pytest.mark.integration
def test_normalize_requires_the_record(tools, tmp_path, make_source):
    source, result = make_source(), tmp_path / "result.mp3"
    edit = C._edit_ape_items
    with patch.object(C, "_edit_ape_items", side_effect=lambda path, values, added=(): edit(path, values)):
        row = normalize(source, result, tools)
    assert row["status"] == "FAILED" and "metadata" in row["warnings"], row
    assert result.read_bytes() == source.read_bytes()


@pytest.mark.integration
def test_damaged_record_is_refused(tools, tmp_path, make_source):
    source, result = make_source(), tmp_path / "result.mp3"
    normalize(source, result, tools)
    damaged = APEv2(result)
    damaged[C.REPLAYGAIN_RECORD_TAG] = "four"
    damaged.save(result)
    before = result.read_bytes()
    for row in (C.restore_file(str(result), tools), C.process_file(str(result), tools, target_lufs=-25)):
        assert row["status"] == "FAILED" and "damaged" in row["warnings"], row
    assert result.read_bytes() == before


@pytest.mark.integration
@pytest.mark.parametrize("steps", [4, -3])
def test_opposite_gain_restores_audio_and_tags(tools, tmp_path, make_source, steps):
    source = make_source()
    changed, restored, undone = (tmp_path / name for name in ("changed.mp3", "restored.mp3", "undone.mp3"))
    C.apply_lossless_gain(str(source), str(changed), steps, tools)
    assert texts(changed)["REPLAYGAIN_TRACK_GAIN"] == ["-9.02 dB" if steps == 4 else "+1.52 dB"]
    C.apply_lossless_gain(str(changed), str(restored), -steps, tools)
    id3_end = len(source.read_bytes()) - len(audio_bytes(source))
    assert restored.read_bytes()[:id3_end] == source.read_bytes()[:id3_end]
    assert audio_bytes(restored) == audio_bytes(source)
    # mp3rgain's own undo still finds its tag and restores the same audio.
    shutil.copyfile(changed, undone)
    subprocess.run([tools["mp3rgain"], "-u", str(undone)], check=True, capture_output=True)
    assert audio_bytes(undone) == audio_bytes(source)
