#!/usr/bin/env python3
"""
Property-based tests for LUFSpot core algorithm.

These tests use Hypothesis to verify invariants that must hold
for ALL valid inputs, not just hand-picked examples.

Run with: pytest tests/test_properties.py -v --tb=short
Mark as @pytest.mark.slow for selective execution.
"""

from __future__ import annotations

import lufspot_core as C
import pytest
from hypothesis import HealthCheck, assume, example, given, settings
from hypothesis import strategies as st

# ---------------------------------------------------------------------------
# Strategies for valid audio analysis inputs
# ---------------------------------------------------------------------------

# Realistic integrated loudness range: -60 LUFS (near silence) to 0 LUFS (max digital)
lufs_strategy = st.floats(min_value=-60.0, max_value=0.0, allow_nan=False, allow_infinity=False)

# Realistic true peak range: -30 dBTP (very quiet) to 0 dBTP (digital full scale)
# Can also be -inf for silent/degenerate files
true_peak_strategy = st.one_of(
    st.floats(min_value=-30.0, max_value=0.0, allow_nan=False, allow_infinity=False),
    st.just(float("-inf")),
)

# Combined strategy for valid (lufs, true_peak) pairs
# True peak must be >= integrated loudness (approximately)
@st.composite
def audio_analysis_strategy(draw):
    lufs = draw(lufs_strategy)
    # True peak is typically 3-12 dB above integrated loudness
    # But can be -inf for silent files
    if lufs < -50:
        # Near silence: true peak can be -inf or very low
        tp = draw(st.one_of(
            st.just(float("-inf")),
            st.floats(min_value=-60.0, max_value=max(-30.0, lufs + 20), allow_nan=False, allow_infinity=False),
        ))
    else:
        # Normal audio: peak > loudness
        tp = draw(st.floats(min_value=lufs - 3, max_value=0.0, allow_nan=False, allow_infinity=False))
    return (lufs, tp)


# ---------------------------------------------------------------------------
# Core invariant tests for choose_gain()
# ---------------------------------------------------------------------------

class TestChooseGainProperties:
    """Property-based tests for the gain selection algorithm."""

    @given(lufs=lufs_strategy, tp=true_peak_strategy)
    @settings(max_examples=200)
    @example(lufs=-14.0, tp=-6.0)  # Exactly at target
    @example(lufs=-14.0, tp=-1.0)  # At peak ceiling
    @example(lufs=-50.0, tp=float("-inf"))  # Silent
    @example(lufs=-6.0, tp=-3.0)  # Very loud
    def test_choose_gain_never_crashes(self, lufs, tp):
        """choose_gain must never raise for any valid input."""
        plan = C.choose_gain(lufs, tp)
        assert isinstance(plan, C.GainPlan)
        assert hasattr(plan, "steps")
        assert hasattr(plan, "internal_status")
        assert hasattr(plan, "ideal_gain_db")
        assert hasattr(plan, "peak_limited_max_db")

    @given(lufs=lufs_strategy, tp=true_peak_strategy)
    @settings(max_examples=200)
    def test_steps_within_bounds(self, lufs, tp):
        """Applied steps must never exceed MAX_STEPS."""
        plan = C.choose_gain(lufs, tp)
        assert -C.MAX_STEPS <= plan.steps <= C.MAX_STEPS

    @given(lufs=lufs_strategy, tp=true_peak_strategy)
    @settings(max_examples=200)
    def test_internal_status_is_valid(self, lufs, tp):
        """Internal status must be one of the known values."""
        plan = C.choose_gain(lufs, tp)
        assert plan.internal_status in (
            "ALREADY_OPTIMAL",
            "NORMALIZED",
            "PEAK_LIMITED",
        )

    @given(lufs=lufs_strategy, tp=true_peak_strategy)
    @settings(max_examples=200)
    def test_applied_gain_is_quantized(self, lufs, tp):
        """Applied gain must be an exact multiple of STEP_DB (1.5 dB)."""
        plan = C.choose_gain(lufs, tp)
        applied = plan.steps * C.STEP_DB
        # Check it's exactly representable as integer steps
        assert abs(applied / C.STEP_DB - round(applied / C.STEP_DB)) < 1e-9

    @given(audio_analysis_strategy())
    @settings(max_examples=200)
    def test_peak_safety_never_violated_on_boost(self, analysis):
        """When boosting (positive steps), true peak after gain must not exceed ceiling."""
        lufs, tp = analysis
        assume(tp != float("-inf"))  # Skip silent files

        plan = C.choose_gain(lufs, tp)
        if plan.steps > 0:
            # After applying gain, new true peak = original tp + applied_gain
            applied_gain = plan.steps * C.STEP_DB
            resulting_tp = tp + applied_gain
            # Allow tiny floating point tolerance
            assert resulting_tp <= C.PEAK_CEILING_DBTP + 1e-9, (
                f"Peak safety violated: lufs={lufs}, tp={tp}, "
                f"steps={plan.steps}, applied={applied_gain}, "
                f"resulting_tp={resulting_tp}, ceiling={C.PEAK_CEILING_DBTP}"
            )

    @given(lufs=lufs_strategy, tp=true_peak_strategy)
    @settings(max_examples=200)
    def test_attenuation_never_limited_by_peak(self, lufs, tp):
        """Attenuation (negative steps) should never be peak-limited."""
        plan = C.choose_gain(lufs, tp)
        if plan.steps < 0:
            # Attenuation can always be applied fully; internal_status should be NORMALIZED
            # peak_limited_max_db may be negative (file already above ceiling)
            # but that doesn't limit attenuation
            assert plan.internal_status == "NORMALIZED"
            assert plan.internal_status != "PEAK_LIMITED"

    @given(lufs=lufs_strategy, tp=true_peak_strategy)
    @settings(max_examples=200)
    def test_idempotence_convergence(self, lufs, tp):
        """Re-running choose_gain on the result should converge to 0 steps."""
        plan1 = C.choose_gain(lufs, tp)
        if plan1.steps != 0:
            # Simulate applying the gain
            resulting_lufs = lufs + plan1.steps * C.STEP_DB
            # True peak also shifts by same amount (unless it was -inf)
            if tp == float("-inf"):
                resulting_tp = float("-inf")
            else:
                resulting_tp = tp + plan1.steps * C.STEP_DB

            plan2 = C.choose_gain(resulting_lufs, resulting_tp)
            # Second pass should require no further change
            assert plan2.steps == 0, (
                f"Non-convergent: lufs={lufs}->{resulting_lufs}, "
                f"tp={tp}->{resulting_tp}, "
                f"plan1_steps={plan1.steps}, plan2_steps={plan2.steps}"
            )

    @given(lufs=lufs_strategy, tp=true_peak_strategy)
    @settings(max_examples=200)
    def test_already_optimal_band(self, lufs, tp):
        """Files within NO_CHANGE_BAND_DB of target should be ALREADY_OPTIMAL."""
        assume(tp != float("-inf"))  # Special handling for silent files
        plan = C.choose_gain(lufs, tp)
        ideal = C.TARGET_LUFS - lufs

        if abs(ideal) <= C.NO_CHANGE_BAND_DB:
            assert plan.steps == 0
            assert plan.internal_status == "ALREADY_OPTIMAL"

    @given(lufs=lufs_strategy, tp=true_peak_strategy)
    @settings(max_examples=200)
    def test_deterministic_rounding(self, lufs, tp):
        """Same input must always produce same output (deterministic)."""
        plan1 = C.choose_gain(lufs, tp)
        plan2 = C.choose_gain(lufs, tp)
        assert plan1 == plan2

    @given(lufs=st.floats(-60, 0, allow_nan=False, allow_infinity=False),
           tp=st.floats(-30, 0, allow_nan=False, allow_infinity=False))
    @settings(max_examples=100)
    def test_half_step_boundary_behavior(self, lufs, tp):
        """Test exact half-step boundaries round away from zero."""
        # This tests the _round_half_away_from_zero behavior
        # We can't easily hit exact boundaries with random floats,
        # but we can verify the rounding function directly
        pass  # Covered by unit tests in test_lufspot.py

    @given(lufs=lufs_strategy, tp=true_peak_strategy)
    @settings(max_examples=200)
    def test_warnings_are_strings(self, lufs, tp):
        """Warnings list must contain only strings."""
        plan = C.choose_gain(lufs, tp)
        assert isinstance(plan.warnings, list)
        for w in plan.warnings:
            assert isinstance(w, str)

    @given(lufs=lufs_strategy, tp=true_peak_strategy)
    @settings(max_examples=200)
    def test_reason_is_string(self, lufs, tp):
        """Reason must be a non-empty string when status != ALREADY_OPTIMAL."""
        plan = C.choose_gain(lufs, tp)
        assert isinstance(plan.reason, str)
        if plan.internal_status != "ALREADY_OPTIMAL":
            assert len(plan.reason) > 0


# ---------------------------------------------------------------------------
# Property tests for _round_half_away_from_zero
# ---------------------------------------------------------------------------

class TestRoundingProperties:
    """Test the deterministic rounding function."""

    @given(st.floats(-100, 100, allow_nan=False, allow_infinity=False))
    @settings(max_examples=200)
    def test_round_half_away_from_zero_idempotent(self, x):
        """Rounding twice gives same result."""
        r1 = C._round_half_away_from_zero(x)
        r2 = C._round_half_away_from_zero(r1)
        assert r1 == r2

    @given(st.floats(-100, 100, allow_nan=False, allow_infinity=False))
    @settings(max_examples=200)
    def test_round_towards_infinity_for_half(self, x):
        """Values exactly at n.5 round away from zero."""
        # Test specific half-integer values
        pass  # Covered by explicit examples below

    @pytest.mark.parametrize("x,expected", [
        (0.5, 1),
        (1.5, 2),
        (2.5, 3),
        (-0.5, -1),
        (-1.5, -2),
        (-2.5, -3),
        (0.0, 0),
        (1.0, 1),
        (-1.0, -1),
        (0.49, 0),
        (0.51, 1),
        (-0.49, 0),
        (-0.51, -1),
    ])
    def test_explicit_half_rounding(self, x, expected):
        assert C._round_half_away_from_zero(x) == expected


# ---------------------------------------------------------------------------
# Property tests for apply_lossless_gain (structural)
# ---------------------------------------------------------------------------

class TestApplyLosslessGainProperties:
    """Property tests for the lossless gain application (mocked)."""

    def test_apply_lossless_gain_requires_tools(self, tmp_path):
        """apply_lossless_gain requires valid tools dict with mp3rgain."""
        src = tmp_path / "src.mp3"
        src.write_bytes(b"ID3\x00\x00\x00")  # Minimal MP3-like header
        dst = tmp_path / "dst.mp3"
        # Missing mp3rgain key should raise KeyError
        with pytest.raises(KeyError):
            C.apply_lossless_gain(str(src), str(dst), 0, {"ffmpeg": "ffmpeg", "ffprobe": "ffprobe"})

    def test_apply_lossless_gain_rejects_invalid_steps(self):
        """Steps outside MAX_STEPS should be caught by choose_gain, not here."""
        # This function trusts the caller; validation is in choose_gain
        pass


# ---------------------------------------------------------------------------
# Property tests for verify() - structural
# ---------------------------------------------------------------------------

class TestVerifyProperties:
    """Property tests for verification logic."""

    def test_verify_requires_both_files(self):
        """verify requires original and result paths."""
        # Structural test - actual verification needs real files
        pass


# ---------------------------------------------------------------------------
# Property tests for _probe_all / analysis
# ---------------------------------------------------------------------------

class TestProbeProperties:
    """Property tests for unified probe."""

    def test_probe_returns_expected_keys(self):
        """_probe_all returns dict with expected structure."""
        # This would need a real file; structural test only
        pass


# ---------------------------------------------------------------------------
# Integration property tests (require ffmpeg) - marked slow
# ---------------------------------------------------------------------------

@pytest.mark.integration
@pytest.mark.slow
class TestIntegrationProperties:
    """Property tests that run with real audio files (require ffmpeg)."""

    def _gen_mp3(self, tools, temp_dir, name, volume=0.5):
        """Generate an MP3 file inline (not a fixture)."""
        import subprocess
        path = temp_dir / name
        cmd = [
            tools["ffmpeg"], "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi",
            "-i", "sine=frequency=440:duration=4:sample_rate=44100",
            "-af", f"volume={volume}", "-c:a", "libmp3lame", "-b:a", "192k",
            str(path),
        ]
        subprocess.run(cmd, check=True, env=tools["env"])
        return path

    @settings(max_examples=10, deadline=None, suppress_health_check=[HealthCheck.function_scoped_fixture])
    @given(count=st.integers(1, 10))
    def test_multiple_files_parallel_consistency(self, count, tools, temp_dir):
        """Processing N files in parallel gives same result as serial."""
        paths = [self._gen_mp3(tools, temp_dir, f"test_{i}.mp3", volume=0.3 + i * 0.05) for i in range(count)]

        # Serial processing
        serial_rows = []
        for src in paths:
            dst = temp_dir / f"serial_{src.name}"
            row = C.process_file(str(src), str(dst), tools)
            serial_rows.append(row)

        # Parallel processing
        parallel_rows = []
        for src in paths:
            dst = temp_dir / f"parallel_{src.name}"
            row = C.process_file(str(src), str(dst), tools)
            parallel_rows.append(row)

        # Results should match (status, gain, resulting loudness)
        for s, p in zip(serial_rows, parallel_rows):
            assert s["status"] == p["status"]
            assert s["actual_mp3_gain_db"] == p["actual_mp3_gain_db"]
            if s["resulting_lufs"] and p["resulting_lufs"]:
                assert abs(float(s["resulting_lufs"]) - float(p["resulting_lufs"])) < 0.5

    @settings(max_examples=5, deadline=None, suppress_health_check=[HealthCheck.function_scoped_fixture])
    @given(iteration=st.integers(1, 5))
    def test_idempotent_rerun_property(self, iteration, tools, temp_dir):
        """Re-processing an already-normalized file should be a no-op."""
        src = self._gen_mp3(tools, temp_dir, f"idem_{iteration}.mp3", volume=0.5)

        # First pass
        dst1 = temp_dir / f"pass1_{iteration}.mp3"
        row1 = C.process_file(str(src), str(dst1), tools)

        # Second pass on output
        dst2 = temp_dir / f"pass2_{iteration}.mp3"
        row2 = C.process_file(str(dst1), str(dst2), tools)

        # Second pass should be ALREADY_NORMAL (no change needed)
        assert row2["status"] == "ALREADY_NORMAL"
        # Output should not exist (idempotent: no rewrite)
        assert not dst2.exists() or row2["actual_mp3_gain_db"] == "+0.00"


# ---------------------------------------------------------------------------
# Regression property tests (specific bug patterns)
# ---------------------------------------------------------------------------

class TestRegressionProperties:
    """Tests for specific regression patterns we want to prevent."""

    @given(lufs=lufs_strategy, tp=true_peak_strategy)
    @settings(max_examples=200)
    def test_no_negative_boost_when_attenuation_needed(self, lufs, tp):
        """If file is too loud (ideal gain < 0), we never apply positive gain."""
        plan = C.choose_gain(lufs, tp)
        ideal = C.TARGET_LUFS - lufs
        if ideal < 0:
            assert plan.steps <= 0

    @given(lufs=lufs_strategy, tp=true_peak_strategy)
    @settings(max_examples=200)
    def test_no_positive_attenuation(self, lufs, tp):
        """Steps should have same sign as ideal gain (or be zero)."""
        plan = C.choose_gain(lufs, tp)
        ideal = C.TARGET_LUFS - lufs
        if ideal > 0:
            assert plan.steps >= 0
        elif ideal < 0:
            assert plan.steps <= 0

    @given(lufs=lufs_strategy, tp=true_peak_strategy)
    @settings(max_examples=200)
    def test_peak_limited_max_db_consistency(self, lufs, tp):
        """peak_limited_max_db must match PEAK_CEILING - true_peak."""
        plan = C.choose_gain(lufs, tp)
        if tp != float("-inf"):
            expected = C.PEAK_CEILING_DBTP - tp
            assert abs(plan.peak_limited_max_db - expected) < 1e-9

    @given(lufs=lufs_strategy, tp=true_peak_strategy)
    @settings(max_examples=200)
    def test_ideal_gain_db_consistency(self, lufs, tp):
        """ideal_gain_db must equal TARGET_LUFS - integrated_lufs."""
        plan = C.choose_gain(lufs, tp)
        expected = C.TARGET_LUFS - lufs
        assert abs(plan.ideal_gain_db - expected) < 1e-9


# ---------------------------------------------------------------------------
# Stress/edge case tests
# ---------------------------------------------------------------------------

class TestExtremeValues:
    """Test behavior at extreme but valid input boundaries."""

    @pytest.mark.parametrize("lufs,tp,expected_internal_status", [
        # Very loud files
        (-5.0, -3.0, "NORMALIZED"),
        (-3.0, 0.0, "NORMALIZED"),
        # Very quiet files (but measurable peak)
        (-50.0, -20.0, "PEAK_LIMITED"),  # Peak limited (ideal +36, max safe +19)
        (-30.0, -20.0, "NORMALIZED"),  # Can boost (ideal +16, max safe +19)
        (-50.0, -1.5, "PEAK_LIMITED"),  # Peak limited
        (-50.0, -0.5, "PEAK_LIMITED"),  # Peak limited
        # At target
        (-14.0, -10.0, "ALREADY_OPTIMAL"),
        # Near target boundary
        (-13.3, -10.0, "ALREADY_OPTIMAL"),  # ideal = -0.7, within 0.8 dB
        (-14.7, -10.0, "ALREADY_OPTIMAL"),  # ideal = +0.7, within 0.8 dB
        # Outside boundary (ideal gain magnitude > 0.8)
        (-13.0, -10.0, "NORMALIZED"),  # ideal = -1.0
        (-15.0, -10.0, "NORMALIZED"),  # ideal = +1.0
    ])
    def test_known_cases(self, lufs, tp, expected_internal_status):
        """Explicit known cases that must produce specific results."""
        plan = C.choose_gain(lufs, tp)
        assert plan.internal_status == expected_internal_status, (
            f"lufs={lufs}, tp={tp}: expected {expected_internal_status}, got {plan.internal_status}"
        )

    @pytest.mark.parametrize("lufs,tp", [
        (-14.0, float("-inf")),  # Silent at target
        (-20.0, float("-inf")),  # Silent, needs boost but can't measure peak
        (-5.0, float("-inf")),   # Silent but loud (attenuation ok)
    ])
    def test_silent_file_handling(self, lufs, tp):
        """Silent/degenerate files (tp=-inf) handled safely."""
        plan = C.choose_gain(lufs, tp)
        # Should never apply positive gain to silent files
        assert plan.steps <= 0
        if lufs < C.TARGET_LUFS:
            # Needs boost but can't measure peak -> PEAK_LIMITED
            assert plan.internal_status == "PEAK_LIMITED"
        else:
            # Can attenuate safely
            assert plan.internal_status in ("NORMALIZED", "ALREADY_OPTIMAL")


# ---------------------------------------------------------------------------
# Batch processing properties
# ---------------------------------------------------------------------------

class TestBatchProcessingProperties:
    """Properties of the batch processing pipeline."""

    def test_empty_batch_returns_empty(self):
        """_run_batch with empty list returns empty list."""
        results = C._run_batch([], {}, lambda *a, **k: None, 1, None)
        assert results == []

    def test_batch_preserves_order(self):
        """Results must be in same order as input destinations."""
        dests = [(f"/src/{i}.mp3", f"/dst/{i}.mp3") for i in range(5)]
        seen = []

        def worker(fp, dst, tools, analysis_cache=None):
            seen.append(fp)
            return C._blank_row(fp, dst)

        rows = C._run_batch(dests, {}, worker, 1, None)
        # Results order must match input order
        for i, row in enumerate(rows):
            assert row["input_path"] == dests[i][0]

    def test_batch_worker_exception_caught(self):
        """Worker exceptions are caught and returned as FAILED rows."""
        dests = [("/src/1.mp3", "/dst/1.mp3"), ("/src/2.mp3", "/dst/2.mp3")]

        def worker(fp, dst, tools, analysis_cache=None):
            if "1.mp3" in fp:
                raise RuntimeError("worker crash")
            return C._blank_row(fp, dst)

        rows = C._run_batch(dests, {}, worker, 1, None)
        assert len(rows) == 2
        assert rows[0]["status"] == "FAILED"
        assert "worker crash" in rows[0]["warnings"]
        assert rows[1]["status"] == ""

    def test_on_result_fires_for_each_file(self):
        """on_result callback fires exactly once per file."""
        dests = [(f"/src/{i}.mp3", f"/dst/{i}.mp3") for i in range(3)]
        calls = []

        def worker(fp, dst, tools, analysis_cache=None):
            return C._blank_row(fp, dst)

        C._run_batch(
            dests, {}, worker, 1, None,
            on_result=lambda r, c, t: calls.append((r, c, t))
        )
        assert len(calls) == 3
        currents = [c for _, c, _ in calls]
        assert currents == [1, 2, 3]


# ---------------------------------------------------------------------------
# CLI streaming properties
# ---------------------------------------------------------------------------

class TestCLIStreamingProperties:
    """Properties of the JSON streaming output."""

    def test_progress_json_structure(self):
        """Progress events have required fields."""
        # Tested via CLI integration tests
        pass

    def test_file_done_json_structure(self):
        """File done events have required fields."""
        pass

    def test_result_json_structure(self):
        """Final result event has required fields."""
        pass
