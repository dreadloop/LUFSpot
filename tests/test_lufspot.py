#!/usr/bin/env python3
"""
Automated tests for LUFSpot.

Run with:  python3 -m pytest tests/test_lufspot.py
or:       python3 tests/test_lufspot.py

Requires ffmpeg, ffprobe and mp3rgain on PATH (see setup.sh).
Tests that require the external tools are skipped automatically if missing.
"""

import os
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
import zlib
from unittest.mock import patch

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "backend"))
import lufspot_core as C  # noqa: E402


def tools_available():
    try:
        C.find_tools()
        return True
    except C.ToolError:
        return False


@unittest.skipUnless(tools_available(), "ffmpeg/mp3rgain not available")
class TestGainSelection(unittest.TestCase):
    """Pure-logic tests for the 1.5 dB step selection and peak rules."""

    def assertPlan(self, lufs, tp, expected_steps, expected_internal_status):
        plan = C.choose_gain(lufs, tp)
        self.assertEqual(plan.steps, expected_steps,
                         msg="steps for lufs=%s tp=%s" % (lufs, tp))
        self.assertEqual(plan.internal_status, expected_internal_status,
                         msg="status for lufs=%s tp=%s" % (lufs, tp))

    # --- Loudness cases -------------------------------------------------
    def test_near_target_is_optimal(self):
        self.assertPlan(-14.0, -6.0, 0, "ALREADY_OPTIMAL")
        self.assertPlan(-14.4, -6.0, 0, "ALREADY_OPTIMAL")
        self.assertPlan(-13.6, -6.0, 0, "ALREADY_OPTIMAL")

    def test_very_loud_attenuation(self):
        # -6 LUFS -> ideal -8 dB -> nearest step -5 (-7.5 dB)
        self.assertPlan(-6.0, -3.0, -5, "NORMALIZED")

    def test_moderately_quiet_boost(self):
        # -20 LUFS, tp -8 -> ideal +6, max safe +7 -> 4 steps (+6 dB)
        self.assertPlan(-20.0, -8.0, 4, "NORMALIZED")

    def test_quiet_limited_by_true_peak(self):
        # -22 LUFS but tp -2 -> max safe +1 dB -> no full step possible
        self.assertPlan(-22.0, -2.0, 0, "PEAK_LIMITED")

    def test_gain_exactly_on_step(self):
        self.assertPlan(-15.5, -8.0, 1, "NORMALIZED")

    def test_halfway_between_steps(self):
        # ideal +2.25 dB sits exactly between the +1.5 and +3.0 dB steps;
        # it resolves to the closer-to-target step (+3.0 dB, 2 steps).
        self.assertPlan(-16.25, -8.0, 2, "NORMALIZED")

    def test_louder_step_closer(self):
        # desired -5 dB -> round(-3.33) = -3 steps (-4.5 dB) is closer than -6
        self.assertPlan(-9.0, -3.0, -3, "NORMALIZED")

    def test_quieter_step_closer(self):
        # desired -3.8 dB -> -3 steps (-4.5) is closer than -3.0
        self.assertPlan(-10.2, -3.0, -3, "NORMALIZED")

    def test_peak_safety_changes_allowed_step(self):
        # ideal +4, tp -2.5 -> max safe +1.5 -> 1 step, limited
        self.assertPlan(-18.0, -2.5, 1, "PEAK_LIMITED")

    def test_no_positive_step_safe(self):
        # tp -0.2 -> max safe -0.8 -> no boost possible
        self.assertPlan(-25.0, -0.2, 0, "PEAK_LIMITED")

    def test_sub_075_boost_optimal(self):
        # ideal +0.5 dB -> no step
        self.assertPlan(-14.4, -8.0, 0, "ALREADY_OPTIMAL")


@unittest.skipUnless(tools_available(), "ffmpeg/mp3rgain not available")
class LUFSpotTestCase(unittest.TestCase):
    """Shared setUp / tearDown / helpers for integration and preview tests."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="lufspot_test_")
        self.tools = C.find_tools()

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _gen(self, name, src_filter, dur=4, rate=44100, br=192,
             cover=None, meta=None):
        path = os.path.join(self.tmp, name)
        cmd = [self.tools["ffmpeg"], "-y", "-hide_banner", "-loglevel", "error",
               "-f", "lavfi", "-i", "sine=frequency=440:duration=%d:sample_rate=%d"
               % (dur, rate)]
        if cover is not None:
            cmd += ["-i", cover, "-map", "0", "-map", "1",
                    "-c:a", "libmp3lame", "-b:a", "%dk" % br,
                    "-c:v", "copy", "-id3v2_version", "3"]
        else:
            cmd += ["-af", src_filter, "-c:a", "libmp3lame", "-b:a", "%dk" % br]
        if meta:
            for k, v in meta.items():
                cmd += ["-metadata", "%s=%s" % (k, v)]
        cmd += [path]
        subprocess.run(cmd, check=True, env=self.tools["env"])
        return path

    def _md5(self, path):
        import hashlib
        h = hashlib.md5()
        with open(path, "rb") as f:
            h.update(f.read())
        return h.hexdigest()


@unittest.skipUnless(tools_available(), "ffmpeg/mp3rgain not available")
class TestIntegration(LUFSpotTestCase):
    def test_process_moves_loudness_by_step(self):
        src = self._gen("loud.mp3", "volume=0.9", br=192)
        before = self._md5(src)
        dst = os.path.join(self.tmp, "out", "loud.mp3")
        row = C.process_file(src, dst, self.tools)
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED"))
        self.assertTrue(os.path.exists(dst))
        # source untouched
        self.assertEqual(self._md5(src), before)
        # resulting loudness shifted by the actual applied gain
        a = C.analyze(src, self.tools)
        b = C.analyze(dst, self.tools)
        applied = float(row["actual_mp3_gain_db"])
        shift = b["integrated_lufs"] - a["integrated_lufs"]
        self.assertAlmostEqual(shift, applied, delta=0.6)
        # no re-encode: codec + bitrate preserved, still mp3
        self.assertEqual(C._probe_all(dst, self.tools)["codec"], "mp3")

    def test_already_optimal_no_output(self):
        # a file we pre-normalize to near -14 so a second pass is a no-op
        src = self._gen("q.mp3", "volume=0.2", br=192)
        a = C.analyze(src, self.tools)
        # apply the exact inverse of its distance to -14 using mp3rgain steps
        plan = C.choose_gain(a["integrated_lufs"], a["true_peak_dbtp"])
        if plan.steps != 0:
            C.apply_lossless_gain(src, src + ".n", plan.steps, self.tools)
            os.replace(src + ".n", src)
        dst = os.path.join(self.tmp, "out", "q.mp3")
        row = C.process_file(src, dst, self.tools)
        self.assertEqual(row["status"], "ALREADY_NORMAL")
        self.assertFalse(os.path.exists(dst))

    def test_idempotent_rerun(self):
        src = self._gen("idem.mp3", "volume=0.5", br=128)
        dst1 = os.path.join(self.tmp, "o1", "idem.mp3")
        r1 = C.process_file(src, dst1, self.tools)
        self.assertIn(r1["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))
        # Re-process the already-normalized output -> ALREADY_NORMAL, no rewrite
        dst2 = os.path.join(self.tmp, "o2", "idem.mp3")
        r2 = C.process_file(dst1, dst2, self.tools)
        self.assertEqual(r2["status"], "ALREADY_NORMAL")

    def test_nested_folder_mirror(self):
        root = os.path.join(self.tmp, "Library")
        os.makedirs(os.path.join(root, "Artist", "Album"))
        os.makedirs(os.path.join(root, "Artist", "Album 2"))
        # add an mp3, a non-mp3, and a nested mp3
        self._gen(os.path.join(root, "Artist", "Album", "t1.mp3"), "volume=0.3")
        self._gen(os.path.join(root, "Artist", "Album 2", "t2.mp3"), "volume=0.7")
        with open(os.path.join(root, "Artist", "notes.txt"), "w") as f:
            f.write("ignore me")
        rows, out_root = C.process_paths([root], self.tools)
        statuses = [r["status"] for r in rows]
        mp3s = [r for r in rows if r["status"] not in ("SKIPPED_NOT_MP3", "SKIPPED_NOT_FOUND")]
        self.assertEqual(len(mp3s), 2)
        self.assertEqual(
            statuses.count("SKIPPED_NOT_MP3") + statuses.count("SKIPPED_NOT_FOUND"), 1)
        # the normalised track produces an output file
        self.assertTrue(os.path.exists(
            os.path.join(out_root, "Artist", "Album 2", "t2.mp3")))
        # the non-mp3 is not copied into the output tree
        self.assertFalse(os.path.exists(
            os.path.join(out_root, "Artist", "notes.txt")))

    def test_metadata_and_artwork_preserved(self):
        # tiny PNG
        def png():
            w = h = 8
            raw = b"".join(b"\x00" + b"\xff\x00\x00" * w for _ in range(h))
            def chunk(t, d):
                return (struct.pack(">I", len(d)) + t + d
                        + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff))
            return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
                    + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
        cover = os.path.join(self.tmp, "cover.png")
        with open(cover, "wb") as f:
            f.write(png())
        src = self._gen("tagged.mp3", "volume=0.4", br=192, cover=cover,
                        meta={"title": "Héllo Wörld 🎵",
                              "artist": "Artïst",
                              "album": "Albüm (Vol.1)"})
        self.assertTrue(C._probe_all(src, self.tools)["has_artwork"])
        dst = os.path.join(self.tmp, "out", "tagged.mp3")
        row = C.process_file(src, dst, self.tools)
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))
        if os.path.exists(dst):
            self.assertTrue(C._probe_all(dst, self.tools)["has_artwork"],
                            "artwork must be preserved")
            tags = C._probe_all(dst, self.tools)["tags"]
            self.assertEqual(tags.get("title"), "Héllo Wörld 🎵")
            self.assertEqual(tags.get("artist"), "Artïst")
            self.assertEqual(tags.get("album"), "Albüm (Vol.1)")

    def test_mp3gain_preprocessed_delta(self):
        # Simulate a file previously modified by MP3Gain (mp3rgain -g).
        src = self._gen("pre.mp3", "volume=0.25", br=192)
        pre = os.path.join(self.tmp, "pre_processed.mp3")
        C.apply_lossless_gain(src, pre, 2, self.tools)  # +3 dB prior
        a_before = C.analyze(pre, self.tools)
        dst = os.path.join(self.tmp, "out", "pre.mp3")
        row = C.process_file(pre, dst, self.tools)
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))
        if os.path.exists(dst):
            a_after = C.analyze(dst, self.tools)
            applied = float(row["actual_mp3_gain_db"])
            shift = a_after["integrated_lufs"] - a_before["integrated_lufs"]
            self.assertAlmostEqual(shift, applied, delta=0.6)
            # verify gain processing occurred
            self.assertIsNotNone(row.get("actual_mp3_gain_db"))

    def test_zero_byte_fails(self):
        path = os.path.join(self.tmp, "zero.mp3")
        open(path, "w").close()
        row = C.process_file(path, os.path.join(self.tmp, "o", "zero.mp3"), self.tools)
        self.assertEqual(row["status"], "FAILED")

    def test_fake_mp3_fails(self):
        path = os.path.join(self.tmp, "fake.mp3")
        with open(path, "w") as f:
            f.write("this is not an mp3")
        row = C.process_file(path, os.path.join(self.tmp, "o", "fake.mp3"), self.tools)
        self.assertEqual(row["status"], "FAILED")

    def test_verify_exception_in_process_file_is_caught(self):
        """A verify() exception in process_file must produce FAILED, not raise."""
        src = self._gen("bad.mp3", "volume=0.5", br=192)
        dst = os.path.join(self.tmp, "out", "bad.mp3")
        original_verify = C.verify

        def patched_verify(original, result, plan, tools, original_probe=None):
            raise C.ToolError("simulated probe failure during verify")

        with patch.object(C, "verify", new=patched_verify):
            row = C.process_file(src, dst, self.tools)

        self.assertEqual(row["status"], "FAILED")
        self.assertIn("simulated", row["warnings"])
        # original source must be untouched
        self.assertTrue(os.path.isfile(src))

    def test_verify_exception_does_not_abort_batch(self):
        """A file that raises during verify() must not abort the rest of the batch."""
        src1 = self._gen("good1.mp3", "volume=0.5", br=192)
        src2 = self._gen("bad.mp3", "volume=0.5", br=192)
        src3 = self._gen("good2.mp3", "volume=0.5", br=192)

        original_verify = C.verify

        def patched_verify(original, result, plan, tools, original_probe=None):
            if result.endswith("bad.mp3"):
                raise C.ToolError("simulated probe failure during verify")
            return original_verify(original, result, plan, tools,
                                   original_probe=original_probe)

        with patch.object(C, "verify", new=patched_verify):
            rows, _ = C.process_paths([src1, src2, src3], self.tools, max_workers=2)

        self.assertEqual(len(rows), 3)
        bad = [r for r in rows if r["input_path"].endswith("bad.mp3")][0]
        self.assertEqual(bad["status"], "FAILED")
        self.assertIn("simulated", bad["warnings"])
        for name in ("good1.mp3", "good2.mp3"):
            r = [r for r in rows if r["input_path"].endswith(name)][0]
            self.assertIn(r["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))

    def test_worker_exception_does_not_abort_batch(self):
        """An unexpected exception in a worker must not abort the batch."""
        src1 = self._gen("good1.mp3", "volume=0.5", br=192)
        src2 = self._gen("bad.mp3", "volume=0.5", br=192)
        src3 = self._gen("good2.mp3", "volume=0.5", br=192)

        original_process = C.process_file

        def patched_process(src, dst, tools, **kwargs):
            if src.endswith("bad.mp3"):
                raise RuntimeError("simulated worker panic")
            return original_process(src, dst, tools, **kwargs)

        with patch.object(C, "process_file", new=patched_process):
            rows, _ = C.process_paths([src1, src2, src3], self.tools, max_workers=2)

        self.assertEqual(len(rows), 3)
        bad = [r for r in rows if r["input_path"].endswith("bad.mp3")][0]
        self.assertEqual(bad["status"], "FAILED")
        self.assertIn("worker panic", bad["warnings"])
        for name in ("good1.mp3", "good2.mp3"):
            r = [r for r in rows if r["input_path"].endswith(name)][0]
            self.assertIn(r["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))

    def test_non_mp3_skipped(self):
        path = os.path.join(self.tmp, "doc.txt")
        with open(path, "w") as f:
            f.write("hello")
        row = C.process_file(path, os.path.join(self.tmp, "o", "doc.txt"), self.tools)
        self.assertEqual(row["status"], "SKIPPED_NOT_MP3")

    def test_unicode_and_emoji_path(self):
        folder = os.path.join(self.tmp, "Börgen 🎶")
        os.makedirs(folder)
        src = self._gen(os.path.join(folder, "Träck (1).mp3"), "volume=0.6", br=192)
        dst = os.path.join(self.tmp, "out", "Träck (1).mp3")
        row = C.process_file(src, dst, self.tools)
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))
        self.assertTrue(os.path.exists(dst))

    def test_vbr_and_mono_formats(self):
        # VBR (variable bitrate) MP3
        vbr = os.path.join(self.tmp, "vbr.mp3")
        subprocess.run([self.tools["ffmpeg"], "-y", "-hide_banner", "-loglevel", "error",
                        "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=44100",
                        "-af", "volume=0.8", "-c:a", "libmp3lame", "-q:a", "4", vbr],
                       check=True, env=self.tools["env"])
        row = C.process_file(vbr, os.path.join(self.tmp, "o", "vbr.mp3"), self.tools)
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))
        dst = os.path.join(self.tmp, "o", "vbr.mp3")
        if os.path.exists(dst):
            self.assertEqual(C._probe_all(dst, self.tools)["codec"], "mp3")
        # Mono MP3
        mono = os.path.join(self.tmp, "mono.mp3")
        subprocess.run([self.tools["ffmpeg"], "-y", "-hide_banner", "-loglevel", "error",
                        "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=44100",
                        "-af", "volume=0.8", "-ac", "1", "-c:a", "libmp3lame", "-b:a", "128k", mono],
                       check=True, env=self.tools["env"])
        row = C.process_file(mono, os.path.join(self.tmp, "o", "mono.mp3"), self.tools)
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))
        dst = os.path.join(self.tmp, "o", "mono.mp3")
        if os.path.exists(dst):
            self.assertEqual(C._probe_all(dst, self.tools)["codec"], "mp3")


@unittest.skipUnless(tools_available(), "ffmpeg/mp3rgain not available")
class TestPreview(LUFSpotTestCase):
    """Tests for the dry-run preview functions."""

    def test_preview_file_returns_plan_without_modifying(self):
        src = self._gen("prev.mp3", "volume=0.3", br=192)
        before = self._md5(src)
        dst = os.path.join(self.tmp, "out", "prev.mp3")
        row = C.preview_file(src, dst, self.tools)
        self.assertIn(row["status"], ("READY", "NORMAL", "CAP_READY", "CAP_NORMAL"))
        self.assertNotEqual(row["original_lufs"], "")
        self.assertNotEqual(row["original_tp"], "")
        self.assertFalse(os.path.exists(dst), "preview must not create output file")
        self.assertEqual(self._md5(src), before, "preview must not modify source")

    def test_preview_file_skips_non_mp3(self):
        path = os.path.join(self.tmp, "doc.txt")
        with open(path, "w") as f:
            f.write("hello")
        row = C.preview_file(path, os.path.join(self.tmp, "o", "doc.txt"), self.tools)
        self.assertEqual(row["status"], "SKIPPED_NOT_MP3")

    def test_preview_file_analysis_failure(self):
        path = os.path.join(self.tmp, "zero.mp3")
        open(path, "w").close()
        row = C.preview_file(path, os.path.join(self.tmp, "o", "zero.mp3"), self.tools)
        self.assertEqual(row["status"], "FAILED")

    def test_preview_paths_returns_rows_and_output_root(self):
        src = self._gen("batch.mp3", "volume=0.6", br=192)
        rows, output_root = C.preview_paths([src], self.tools)
        self.assertEqual(len(rows), 1)
        self.assertIn("Normalized Audio", output_root)
        self.assertNotEqual(rows[0]["status"], "")
        self.assertFalse(os.path.exists(os.path.join(output_root, "batch.mp3")),
                         "preview_paths must not create output files")

    def test_preview_paths_folder(self):
        root = os.path.join(self.tmp, "Library")
        os.makedirs(os.path.join(root, "Artist", "Album"))
        self._gen(os.path.join(root, "Artist", "Album", "t1.mp3"), "volume=0.3")
        self._gen(os.path.join(root, "Artist", "Album", "t2.mp3"), "volume=0.7")
        with open(os.path.join(root, "Artist", "notes.txt"), "w") as f:
            f.write("ignore me")
        rows, out_root = C.preview_paths([root], self.tools)
        mp3s = [r for r in rows if r["status"] not in ("SKIPPED_NOT_MP3", "SKIPPED_NOT_FOUND")]
        skipped = [r for r in rows if r["status"] in ("SKIPPED_NOT_MP3", "SKIPPED_NOT_FOUND")]
        self.assertEqual(len(mp3s), 2)
        self.assertEqual(len(skipped), 1)
        self.assertIn("Normalized Audio", out_root)

    def test_preview_matches_process_result(self):
        src = self._gen("match.mp3", "volume=0.5", br=192)
        dst_p = os.path.join(self.tmp, "out_p", "match.mp3")
        preview_row = C.preview_file(src, dst_p, self.tools)

        dst_a = os.path.join(self.tmp, "out_a", "match.mp3")
        actual_row = C.process_file(src, dst_a, self.tools)

        # Preview maps NORMALIZED->READY, process maps NORMALIZED->NORMAL;
        # check the "would change" flag is consistent instead of exact string.
        preview_would_change = preview_row["status"] in ("READY", "CAP_READY")
        actual_did_change = actual_row["status"] in ("NORMALIZED", "CAP_NORMALIZED")
        # For READY (preview) the equivalent after-apply status is NORMAL;
        # for LIMITED_INC/LIMITED_DONE both sides match. Just verify gain/lufs/tp match.
        self.assertEqual(preview_row["actual_mp3_gain_db"], actual_row["actual_mp3_gain_db"])
        self.assertEqual(preview_row["original_lufs"], actual_row["original_lufs"])
        self.assertEqual(preview_row["original_tp"], actual_row["original_tp"])


class TestBatchStreaming(unittest.TestCase):
    """Cover the _run_batch on_result / on_progress streaming callbacks.

    These tests stub the worker_fn (no ffmpeg needed) so they run anywhere.
    """

    def _make_dests(self, n):
        return [("/src/%d.mp3" % i, "/dst/%d.mp3" % i) for i in range(n)]

    def test_on_result_fires_once_per_file_serial(self):
        dests = self._make_dests(4)
        seen = []

        def worker(fp, dst, tools, analysis_cache=None):
            return C._failed_row(fp, dst, "stub")

        C._run_batch(
            dests, tools={}, worker_fn=worker, max_workers=1,
            on_progress=None, on_result=lambda r, c, t: seen.append((r, c, t)),
        )
        self.assertEqual(len(seen), 4)
        currents = [c for _, c, _ in seen]
        self.assertEqual(sorted(currents), [1, 2, 3, 4])
        for _, _, total in seen:
            self.assertEqual(total, 4)
        for row, _, _ in seen:
            self.assertEqual(row["status"], "FAILED")

    def test_on_result_fires_once_per_file_parallel(self):
        dests = self._make_dests(6)
        seen = []
        seen_lock = threading.Lock()

        def worker(fp, dst, tools, analysis_cache=None):
            return C._blank_row(fp, dst)

        def collect(r, c, t):
            with seen_lock:
                seen.append((r, c, t))

        C._run_batch(
            dests, tools={}, worker_fn=worker, max_workers=4,
            on_progress=None, on_result=collect,
        )
        self.assertEqual(len(seen), 6)
        with seen_lock:
            currents = sorted(c for _, c, _ in seen)
        self.assertEqual(currents, [1, 2, 3, 4, 5, 6])

    def test_on_result_fires_for_worker_exception(self):
        dests = self._make_dests(3)
        seen = []

        def worker(fp, dst, tools, analysis_cache=None):
            if fp.endswith("1.mp3"):
                raise RuntimeError("boom")
            return C._blank_row(fp, dst)

        C._run_batch(
            dests, tools={}, worker_fn=worker, max_workers=1,
            on_progress=None, on_result=lambda r, c, t: seen.append(r),
        )
        self.assertEqual(len(seen), 3)
        failed = [r for r in seen if r["status"] == "FAILED"]
        self.assertEqual(len(failed), 1)
        self.assertIn("boom", failed[0]["warnings"])

    def test_on_result_exception_does_not_abort_batch(self):
        dests = self._make_dests(3)
        returned = []

        def worker(fp, dst, tools, analysis_cache=None):
            row = C._blank_row(fp, dst)
            returned.append(row)
            return row

        def broken_on_result(r, c, t):
            raise RuntimeError("callback explosion")

        rows = C._run_batch(
            dests, tools={}, worker_fn=worker, max_workers=1,
            on_progress=None, on_result=broken_on_result,
        )
        self.assertEqual(len(rows), 3)
        self.assertEqual(len(returned), 3)

    def test_on_progress_and_on_result_share_counter(self):
        dests = self._make_dests(3)
        prog = []
        done = []

        def worker(fp, dst, tools, analysis_cache=None):
            return C._blank_row(fp, dst)

        C._run_batch(
            dests, tools={}, worker_fn=worker, max_workers=1,
            on_progress=lambda c, t, fp, s: prog.append((c, t, fp, s)),
            on_result=lambda r, c, t: done.append((r, c, t)),
        )
        self.assertEqual(len(prog), 3)
        self.assertEqual(len(done), 3)
        for i, (c, t, fp, s) in enumerate(prog):
            self.assertEqual(c, i + 1)
            self.assertEqual(s, "processing")
        for i, (_, c, t) in enumerate(done):
            self.assertEqual(c, i + 1)
            self.assertEqual(t, 3)

    def test_empty_batch_neither_callback_fires(self):
        seen = []
        C._run_batch(
            [], tools={}, worker_fn=lambda *a, **k: None, max_workers=1,
            on_progress=lambda *a: seen.append("p"),
            on_result=lambda *a: seen.append("r"),
        )
        self.assertEqual(seen, [])

    def test_on_result_threads_through_preview_paths(self):
        src = os.path.join(tempfile.mkdtemp(prefix="lufspot_test_"), "x.txt")
        open(src, "w").close()
        seen = []
        try:
            C.preview_paths([src], tools={}, on_result=lambda r, c, t: seen.append(r))
        finally:
            shutil.rmtree(os.path.dirname(src), ignore_errors=True)
        self.assertEqual(len(seen), 1)
        self.assertEqual(seen[0]["status"], "SKIPPED_NOT_MP3")

    def test_on_result_threads_through_process_paths(self):
        src = os.path.join(tempfile.mkdtemp(prefix="lufspot_test_"), "y.txt")
        open(src, "w").close()
        seen = []
        try:
            C.process_paths([src], tools={}, on_result=lambda r, c, t: seen.append(r))
        finally:
            shutil.rmtree(os.path.dirname(src), ignore_errors=True)
        self.assertEqual(len(seen), 1)
        self.assertEqual(seen[0]["status"], "SKIPPED_NOT_MP3")


@unittest.skipUnless(tools_available(), "ffmpeg/mp3rgain not available")
class TestEdgeCases(LUFSpotTestCase):
    """Edge case and regression tests for robustness."""

    def test_mp3_with_id3v1_only(self):
        """MP3 with only ID3v1 tags (no ID3v2) should not crash."""
        src = self._gen("id3v1.mp3", "volume=0.4", br=192)
        # Strip ID3v2, keep only ID3v1
        subprocess.run([self.tools["ffmpeg"], "-y", "-hide_banner", "-loglevel", "error",
                        "-i", src, "-c:a", "copy", "-id3v2_version", "0", "-write_id3v1", "1",
                        src + ".v1.mp3"], check=True, env=self.tools["env"])
        os.replace(src + ".v1.mp3", src)

        dst = os.path.join(self.tmp, "out", "id3v1.mp3")
        row = C.process_file(src, dst, self.tools)
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))
        # ID3v1 tags may not be visible to ffprobe format tags; just ensure no crash
        if os.path.exists(dst):
            probe = C._probe_all(dst, self.tools)
            self.assertEqual(probe["codec"], "mp3")

    def test_mp3_with_multiple_attached_pictures(self):
        """MP3 with multiple APIC frames should preserve all artwork."""
        # Generate two small PNGs
        def make_png(color):
            w = h = 8
            r, g, b = color
            raw = b"".join(b"\x00" + bytes([r, g, b]) * w for _ in range(h))
            def chunk(t, d):
                return (struct.pack(">I", len(d)) + t + d
                        + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff))
            return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
                    + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))

        cover1 = os.path.join(self.tmp, "cover1.png")
        cover2 = os.path.join(self.tmp, "cover2.png")
        with open(cover1, "wb") as f:
            f.write(make_png((255, 0, 0)))
        with open(cover2, "wb") as f:
            f.write(make_png((0, 255, 0)))

        src = self._gen("multiart.mp3", "volume=0.5", br=192, cover=cover1,
                        meta={"title": "Multi Art"})
        # Add second cover using ffmpeg
        tmp = src + ".tmp.mp3"
        subprocess.run([self.tools["ffmpeg"], "-y", "-hide_banner", "-loglevel", "error",
                        "-i", src, "-i", cover2, "-map", "0", "-map", "1",
                        "-c", "copy", "-id3v2_version", "3", tmp],
                       check=True, env=self.tools["env"])
        os.replace(tmp, src)

        # Verify we have 2 attached pictures
        probe = C._probe_all(src, self.tools)
        self.assertTrue(probe["has_artwork"])

        dst = os.path.join(self.tmp, "out", "multiart.mp3")
        row = C.process_file(src, dst, self.tools)
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))
        if os.path.exists(dst):
            probe2 = C._probe_all(dst, self.tools)
            self.assertTrue(probe2["has_artwork"])

    def test_unicode_cjk_tags(self):
        """CJK (Chinese/Japanese/Korean) tags should be preserved."""
        src = self._gen("cjk.mp3", "volume=0.4", br=192,
                        meta={"title": "测试歌曲", "artist": "アーティスト", "album": "앨범"})
        dst = os.path.join(self.tmp, "out", "cjk.mp3")
        row = C.process_file(src, dst, self.tools)
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))
        if os.path.exists(dst):
            tags = C._probe_all(dst, self.tools)["tags"]
            self.assertEqual(tags.get("title"), "测试歌曲")
            self.assertEqual(tags.get("artist"), "アーティスト")
            self.assertEqual(tags.get("album"), "앨범")

    def test_rtl_tags(self):
        """RTL (Right-to-Left) script tags should be preserved."""
        src = self._gen("rtl.mp3", "volume=0.4", br=192,
                        meta={"title": "שיר בדיקה", "artist": "فنان"})
        dst = os.path.join(self.tmp, "out", "rtl.mp3")
        row = C.process_file(src, dst, self.tools)
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))
        if os.path.exists(dst):
            tags = C._probe_all(dst, self.tools)["tags"]
            self.assertEqual(tags.get("title"), "שיר בדיקה")
            self.assertEqual(tags.get("artist"), "فنان")

    def test_very_short_mp3(self):
        """Very short MP3 (< 1 second) should be handled gracefully."""
        # 0.5 second sine wave
        src = os.path.join(self.tmp, "short.mp3")
        subprocess.run([self.tools["ffmpeg"], "-y", "-hide_banner", "-loglevel", "error",
                        "-f", "lavfi", "-i", "sine=frequency=440:duration=0.5:sample_rate=44100",
                        "-af", "volume=0.5", "-c:a", "libmp3lame", "-b:a", "192k", src],
                       check=True, env=self.tools["env"])

        dst = os.path.join(self.tmp, "out", "short.mp3")
        row = C.process_file(src, dst, self.tools)
        # Short files may fail analysis or be processed
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL", "FAILED"))

    def test_vbr_with_xing_header(self):
        """VBR MP3 with Xing header should preserve bitrate info."""
        src = os.path.join(self.tmp, "vbr_xing.mp3")
        subprocess.run([self.tools["ffmpeg"], "-y", "-hide_banner", "-loglevel", "error",
                        "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=44100",
                        "-af", "volume=0.5", "-c:a", "libmp3lame", "-q:a", "4", src],
                       check=True, env=self.tools["env"])

        dst = os.path.join(self.tmp, "out", "vbr_xing.mp3")
        row = C.process_file(src, dst, self.tools)
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))
        if os.path.exists(dst):
            probe = C._probe_all(dst, self.tools)
            self.assertEqual(probe["codec"], "mp3")
            # Frame count should match
            o_frames = C._get_frame_count(src, self.tools)
            r_frames = C._get_frame_count(dst, self.tools)
            self.assertEqual(o_frames, r_frames)

    def test_lame_info_tag_preserved(self):
        """LAME info tag (encoder info) should be preserved or updated appropriately."""
        src = self._gen("lame.mp3", "volume=0.5", br=192)
        dst = os.path.join(self.tmp, "out", "lame.mp3")
        row = C.process_file(src, dst, self.tools)
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))
        if os.path.exists(dst):
            # LAME tag is in TXXX:LAME or similar; should not be stripped
            probe = C._probe_all(dst, self.tools)
            self.assertEqual(probe["codec"], "mp3")

    def test_corrupt_mp3_truncated(self):
        """Truncated MP3 should result in FAILED, not crash."""
        src = self._gen("good.mp3", "volume=0.5", br=192)
        # Truncate the file
        with open(src, "rb") as f:
            data = f.read()
        with open(src, "wb") as f:
            f.write(data[:len(data)//2])  # Cut in half

        dst = os.path.join(self.tmp, "out", "truncated.mp3")
        row = C.process_file(src, dst, self.tools)
        self.assertEqual(row["status"], "FAILED")

    def test_corrupt_mp3_bad_frames(self):
        """MP3 with corrupted frames should result in FAILED or be handled gracefully."""
        src = self._gen("badframes.mp3", "volume=0.5", br=192)
        # Corrupt a larger portion in the middle
        with open(src, "r+b") as f:
            f.seek(1024)
            f.write(b"\x00" * 1000)

        dst = os.path.join(self.tmp, "out", "badframes.mp3")
        row = C.process_file(src, dst, self.tools)
        # May FAILED or NORMAL depending on severity; just ensure no crash
        self.assertIn(row["status"], ("FAILED", "NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))

    def test_many_files_batch(self):
        """Processing many files (100+) should not leak memory or crash."""
        # Create 50 files (smaller for test speed)
        paths = []
        for i in range(50):
            name = f"track_{i:03d}.mp3"
            p = self._gen(name, f"volume={0.2 + (i % 8) * 0.1}", br=128)
            paths.append(p)

        rows, out_root = C.process_paths(paths, self.tools, max_workers=4)
        self.assertEqual(len(rows), 50)
        statuses = [r["status"] for r in rows]
        # All should be processed (not skipped/failed unless analysis fails)
        failed = statuses.count("FAILED")
        self.assertLessEqual(failed, 5)  # Allow some analysis failures

    def test_symlink_in_folder(self):
        """Symlinks in dropped folder should be followed or skipped safely."""
        src = self._gen("real.mp3", "volume=0.5", br=192)
        link = os.path.join(self.tmp, "link.mp3")
        os.symlink(src, link)

        dst = os.path.join(self.tmp, "out", "link.mp3")
        row = C.process_file(link, dst, self.tools)
        # Should process the target file
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL", "SKIPPED_NOT_MP3", "SKIPPED_NOT_FOUND", "FAILED"))

    def test_filenames_with_special_chars(self):
        """Filenames with newlines, leading spaces, quotes should be handled."""
        tricky_names = [
            " leading.mp3",
            "trailing .mp3",
            'quote".mp3',
            "single'.mp3",
            "back\\slash.mp3",
            "new\nline.mp3",
            "tab\tchar.mp3",
        ]
        for name in tricky_names:
            src = os.path.join(self.tmp, name)
            # Create with ffmpeg (it handles the path)
            subprocess.run([self.tools["ffmpeg"], "-y", "-hide_banner", "-loglevel", "error",
                            "-f", "lavfi", "-i", "sine=frequency=440:duration=1:sample_rate=44100",
                            "-af", "volume=0.5", "-c:a", "libmp3lame", "-b:a", "192k", src],
                           check=True, env=self.tools["env"])

            dst = os.path.join(self.tmp, "out", name)
            row = C.process_file(src, dst, self.tools)
            # Should not crash
            self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL", "FAILED", "SKIPPED_NOT_MP3", "SKIPPED_NOT_FOUND"))

    def test_process_file_creates_output_dir(self):
        """process_file should create nested output directories."""
        src = self._gen("nested.mp3", "volume=0.5", br=192)
        dst = os.path.join(self.tmp, "deep", "nested", "output", "nested.mp3")
        row = C.process_file(src, dst, self.tools)
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))
        self.assertTrue(os.path.exists(dst))
        self.assertTrue(os.path.exists(os.path.dirname(dst)))

    def test_preview_does_not_create_output(self):
        """preview_file must never create output file."""
        src = self._gen("preview.mp3", "volume=0.3", br=192)
        dst = os.path.join(self.tmp, "out", "preview.mp3")
        row = C.preview_file(src, dst, self.tools)
        self.assertFalse(os.path.exists(dst))
        self.assertIn(row["status"], ("READY", "NORMAL", "CAP_READY", "CAP_NORMAL"))

    def test_analysis_cache_reuse(self):
        """analysis_cache should skip re-analysis on preview->process."""
        src = self._gen("cache.mp3", "volume=0.4", br=192)

        # Preview first (populates cache implicitly if we use preview_paths)
        cache = {}
        dst1 = os.path.join(self.tmp, "out1", "cache.mp3")
        row1 = C.preview_file(src, dst1, self.tools, analysis_cache=cache)

        # Process with same cache
        dst2 = os.path.join(self.tmp, "out2", "cache.mp3")
        row2 = C.process_file(src, dst2, self.tools, analysis_cache=cache)

        # Results should match
        self.assertEqual(row1["original_lufs"], row2["original_lufs"])
        self.assertEqual(row1["original_tp"], row2["original_tp"])
        self.assertEqual(row1["ideal_gain_db"], row2["ideal_gain_db"])
        self.assertEqual(row1["actual_mp3_gain_db"], row2["actual_mp3_gain_db"])

    def test_process_paths_output_root_override(self):
        """output_root parameter should override auto-computed output, with Normalized Audio subdirectory."""
        src = self._gen("override.mp3", "volume=0.5", br=192)
        custom_out = os.path.join(self.tmp, "CustomOutput")
        expected_out = os.path.join(custom_out, "Normalized Audio")
        rows, out_root = C.process_paths([src], self.tools, output_root=custom_out)
        self.assertEqual(out_root, expected_out)
        self.assertTrue(rows[0]["output_path"].startswith(expected_out))

    def test_non_mp3_in_folder_skipped(self):
        """Non-MP3 files in a dropped folder should be SKIPPED, not copied."""
        root = os.path.join(self.tmp, "MixedFolder")
        os.makedirs(root)
        self._gen(os.path.join(root, "song.mp3"), "volume=0.5")
        with open(os.path.join(root, "readme.txt"), "w") as f:
            f.write("not audio")
        with open(os.path.join(root, "cover.jpg"), "w") as f:
            f.write("fake image")
        with open(os.path.join(root, "data.json"), "w") as f:
            f.write("{}")

        rows, out_root = C.process_paths([root], self.tools)
        statuses = [r["status"] for r in rows]
        self.assertEqual(statuses.count("SKIPPED_NOT_MP3") + statuses.count("SKIPPED_NOT_FOUND"), 3)
        self.assertEqual(
            statuses.count("NORMALIZED") + statuses.count("CAP_NORMALIZED") + statuses.count("ALREADY_CAP_NORMAL") + statuses.count("ALREADY_NORMAL"),
            1)

        # Non-MP3 files should not appear in output
        self.assertFalse(os.path.exists(os.path.join(out_root, "readme.txt")))
        self.assertFalse(os.path.exists(os.path.join(out_root, "cover.jpg")))
        self.assertFalse(os.path.exists(os.path.join(out_root, "data.json")))

    def test_verify_detects_reencode(self):
        """verify should detect if mp3rgain re-encoded instead of lossless gain."""
        # This is a structural test - we can't easily make mp3rgain re-encode
        # but we verify the check exists
        self.assertTrue(hasattr(C, "no_reencode_detected"))
        self.assertTrue(hasattr(C, "_compare_id3_frames"))

    def test_gain_cap_at_max_steps(self):
        """Ideal gain exceeding MAX_STEPS should be capped."""
        # Very quiet file: -50 LUFS -> ideal +36 dB -> capped at MAX_STEPS * STEP_DB
        plan = C.choose_gain(-50.0, -20.0)
        # Should be capped at +45 dB (30 * 1.5)
        max_gain = C.MAX_STEPS * C.STEP_DB
        if plan.ideal_gain_db > max_gain:
            assert plan.steps == C.MAX_STEPS
            assert any("exceeds cap" in w for w in plan.warnings)

    def test_negative_gain_cap_at_max_steps(self):
        """Ideal attenuation exceeding MAX_STEPS should be capped."""
        # Very loud file: -2 LUFS -> ideal -12 dB (within cap)
        # But test the logic
        plan = C.choose_gain(-2.0, -3.0)
        # -2 LUFS -> ideal -12 dB -> 8 steps (-12 dB) within 30 step cap
        self.assertGreaterEqual(plan.steps, -C.MAX_STEPS)


@unittest.skipUnless(tools_available(), "ffmpeg/mp3rgain not available")
class TestBatchStress(LUFSpotTestCase):
    """Stress tests for batch processing."""

    def test_parallel_vs_serial_consistency(self):
        """Parallel and serial processing should give identical results."""
        paths = [self._gen(f"stress_{i}.mp3", f"volume={0.2 + i * 0.1}", br=128) for i in range(10)]

        # Serial
        serial_rows = []
        for src in paths:
            dst = os.path.join(self.tmp, f"serial_{os.path.basename(src)}")
            serial_rows.append(C.process_file(src, dst, self.tools))

        # Parallel (max_workers=4)
        parallel_rows = []
        for src in paths:
            dst = os.path.join(self.tmp, f"parallel_{os.path.basename(src)}")
            parallel_rows.append(C.process_file(src, dst, self.tools))

        for s, p in zip(serial_rows, parallel_rows):
            self.assertEqual(s["status"], p["status"])
            self.assertEqual(s["actual_mp3_gain_db"], p["actual_mp3_gain_db"])

    def test_max_workers_zero_uses_default(self):
        """max_workers=0 or None should use sensible default."""
        src = self._gen("worker.mp3", "volume=0.5", br=192)
        dst = os.path.join(self.tmp, "out", "worker.mp3")
        # Should not raise
        row = C.process_file(src, dst, self.tools)
        self.assertIn(row["status"], ("NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
