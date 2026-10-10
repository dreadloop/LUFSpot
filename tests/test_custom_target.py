"""Custom targets preserve lossless planning, cache identity, and publication safety."""

from __future__ import annotations

import json
from csv import DictReader
from unittest.mock import patch

import lufspot_core as C
import lufspot_worker as W
import pytest
from hypothesis import example, given, settings
from hypothesis import strategies as st


@pytest.mark.parametrize("lufs,tp", [(-20, -10), (-11, 0), (-14.4, -3), (-18, -2)])
def test_default_target_is_unchanged(lufs, tp):
    assert C.choose_gain(lufs, tp) == C.choose_gain(lufs, tp, -14)


@pytest.mark.parametrize("target,lufs,tp,steps,status", [
    (-30, -18, -3, -8, "NORMALIZED"),
    (-5, -11, -10, 4, "NORMALIZED"),
    (-16.5, -21, -10, 3, "NORMALIZED"),
    (-16.5, -12, -1, -3, "NORMALIZED"),
    (-16.5, -17.2, -4, 0, "ALREADY_OPTIMAL"),
    (-5, -20, -2, 0, "PEAK_LIMITED"),
    (-5, -20, -4, 1, "PEAK_LIMITED"),
])
def test_custom_gain_plans(target, lufs, tp, steps, status):
    plan = C.choose_gain(lufs, tp, target)
    assert plan.ideal_gain_db == target - lufs
    assert plan.steps == steps
    assert plan.internal_status == status
    if steps and status == "NORMALIZED":
        assert f"{target:g} LUFS" in plan.reason


INVALID_TARGETS = [None, True, False, "-14", float("nan"), float("inf"),
                   -30.1, -4.9, -14.25, 0, 10**400, [], {}]


@pytest.mark.parametrize("target", INVALID_TARGETS)
def test_invalid_targets_fail_before_audio_work(tmp_path, target):
    with patch.object(C, "analyze") as analyze, patch.object(C, "_build_destinations") as collect:
        with pytest.raises(ValueError, match="Enter a target"):
            C.preview_file(str(tmp_path / "a.mp3"), None, {}, target_lufs=target)
        with pytest.raises(ValueError, match="Enter a target"):
            C.process_paths([str(tmp_path)], {}, target_lufs=target)
        analyze.assert_not_called()
        collect.assert_not_called()
    with patch.object(W.C, "find_tools") as tools:
        with pytest.raises(W.RequestError, match="Enter a target"):
            W.run({"protocol_version": 4, "operation": "analyze",
                   "paths": [str(tmp_path)], "target_lufs": target})
        tools.assert_not_called()


@pytest.mark.parametrize("target", INVALID_TARGETS)
def test_private_row_and_batch_validate_before_error_reporting(target):
    with pytest.raises(ValueError, match="Enter a target"):
        C._blank_row("in.mp3", "out.mp3", target)
    with patch.object(C, "process_file") as worker:
        with pytest.raises(ValueError, match="Enter a target"):
            C._run_batch([("in.mp3", "out.mp3")], {}, worker, 1, None, target_lufs=target)
        worker.assert_not_called()


def test_batch_worker_failure_retains_custom_target_and_original_error():
    with patch.object(C, "process_file", side_effect=RuntimeError("original worker error")) as worker:
        rows = C._run_batch([("in.mp3", "out.mp3")], {}, worker, 1, None, target_lufs=-16.5)
    assert rows[0]["status"] == "FAILED"
    assert rows[0]["target_lufs"] == "-16.5"
    assert rows[0]["warnings"] == "Could not process the file: original worker error"


def test_csv_contains_the_target_value_for_each_row(tmp_path):
    # CSV may combine rows from different runs, while the UI uses one target.
    rows = [C._blank_row("first.mp3", None, -16.5), C._blank_row("second.mp3", None, -30)]
    report = tmp_path / "report.csv"
    C.write_csv(str(report), rows)
    with report.open(newline="") as stream:
        written = list(DictReader(stream))
    assert [row["target_lufs"] for row in written] == ["-16.5", "-30"]


@pytest.mark.parametrize("operation", ["analyze", "normalize"])
@pytest.mark.parametrize("target", [None, -30, -16.5, -5])
def test_worker_passes_target_to_core(tmp_path, capsys, operation, target):
    request = {"protocol_version": 4, "operation": operation,
               "paths": [str(tmp_path / "a.mp3")]}
    if target is not None:
        request["target_lufs"] = target
    function = "preview_paths" if operation == "analyze" else "process_paths"
    with (patch.object(W.C, "find_tools", return_value={}),
          patch.object(W.C, "install_signal_handlers"),
          patch.object(W.C, function, return_value=([], str(tmp_path))) as process,
          patch.object(W.C, "write_csv")):
        assert W.run(request) == 0
    assert process.call_args.kwargs["target_lufs"] == (-14 if target is None else target)
    assert json.loads(capsys.readouterr().out)["type"] == "result"


def test_worker_rejects_old_protocol():
    with pytest.raises(W.RequestError):
        W._validate_request({"protocol_version": 3, "operation": "analyze", "paths": ["/a.mp3"]})


def test_retarget_uses_measurements_but_revalidates_changed_source(tmp_path):
    source = tmp_path / "a.mp3"
    source.write_bytes(b"original")
    analysis = {"ok": True, "integrated_lufs": -20, "true_peak_dbtp": -10,
                "error": None, "probe_info": {"codec": "mp3"}}
    with patch.object(C, "analyze", return_value=analysis) as analyze:
        first, _ = C.preview_paths([str(source)], {}, target_lufs=-14)
        cache = {str(source): first[0]["_analysis_cache_entry"]}
        second, _ = C.preview_paths([str(source)], {}, analysis_cache=cache, target_lufs=-17)
        assert analyze.call_count == 1
        assert first[0]["actual_mp3_gain_db"] == "+6.00"
        assert second[0]["actual_mp3_gain_db"] == "+3.00"
        assert second[0]["target_lufs"] == "-17"
        source.write_bytes(b"changed")
        C.preview_paths([str(source)], {}, analysis_cache=cache, target_lufs=-17)
        assert analyze.call_count == 2


@pytest.mark.slow
@given(target=st.integers(-300, -50), lufs=st.floats(-60, 0), tp=st.floats(-60, 0))
@example(target=-158, lufs=-52.625, tp=-39)
@example(target=-50, lufs=-60, tp=-60)
@settings(max_examples=300)
def test_custom_targets_keep_boosts_safe_and_converge(target, lufs, tp):
    target_lufs = target / 10
    plan = C.choose_gain(lufs, tp, target_lufs)
    assert abs(plan.steps) <= C.MAX_STEPS
    if plan.steps > 0:
        assert tp + plan.steps * C.EXACT_STEP_DB <= C.PEAK_CEILING_DBTP + 1e-9
    # A target within the per-pass gain cap must need no correction after an
    # uncapped adjustment. Peak caps also prohibit another safe boost.
    if abs(plan.ideal_gain_db) <= C.MAX_STEPS * C.STEP_DB and plan.steps:
        gain = plan.steps * C.EXACT_STEP_DB
        assert C.choose_gain(lufs + gain, tp + gain, target_lufs).steps == 0
    # Sources beyond the 30-step safety cap may still need a second pass.
    for _ in range(2):
        if plan.steps == 0:
            break
        gain = plan.steps * C.EXACT_STEP_DB
        lufs, tp = lufs + gain, tp + gain
        plan = C.choose_gain(lufs, tp, target_lufs)
    assert plan.steps == 0


@pytest.mark.integration
@pytest.mark.parametrize("target", [-30, -16.5, -5])
def test_custom_target_verified_mp3_and_repeat_no_copy(generate_mp3, tools, temp_dir, target):
    source = generate_mp3("source.mp3", duration=1, meta={"title": "Custom target"})
    before = source.read_bytes()
    destination = temp_dir / "output.mp3"
    row = C.process_file(str(source), str(destination), tools, target_lufs=target)
    assert row["status"] in {"NORMALIZED", "CAP_NORMALIZED"}, row
    if row["status"] == "NORMALIZED":
        assert abs(float(row["resulting_lufs"]) - target) <= C.NO_CHANGE_BAND_DB
    else:
        assert float(row["resulting_lufs"]) < target
    if float(row["actual_mp3_gain_db"]) > 0:
        assert float(row["resulting_tp"]) <= C.PEAK_CEILING_DBTP
    assert row["target_lufs"] == f"{target:g}"
    assert source.read_bytes() == before
    repeat = C.process_file(str(destination), str(temp_dir / "repeat.mp3"), tools, target_lufs=target)
    assert repeat["status"] in {"ALREADY_NORMAL", "ALREADY_CAP_NORMAL"}, repeat
    assert not (temp_dir / "repeat.mp3").exists()


@pytest.mark.integration
def test_aggressive_target_with_high_crest_factor_stays_peak_capped(generate_mp3, tools, temp_dir):
    source = generate_mp3("pulsed.mp3", duration=2,
                          src_filter="volume=0.5,aeval='val(0)*lt(mod(t,0.5),0.05)'")
    before = source.read_bytes()
    destination = temp_dir / "capped.mp3"
    row = C.process_file(str(source), str(destination), tools, target_lufs=-5)
    assert row["status"] == "CAP_NORMALIZED", row
    assert float(row["resulting_tp"]) <= C.PEAK_CEILING_DBTP
    assert float(row["resulting_lufs"]) < -5 - C.NO_CHANGE_BAND_DB
    repeat = C.process_file(str(destination), str(temp_dir / "repeat.mp3"), tools, target_lufs=-5)
    assert repeat["status"] == "ALREADY_CAP_NORMAL", repeat
    assert source.read_bytes() == before
    assert not (temp_dir / "repeat.mp3").exists()


@pytest.mark.integration
def test_retarget_publishes_a_new_copy_and_preserves_previous_output(generate_mp3, tools, temp_dir):
    source = generate_mp3("source.mp3", duration=1)
    before = source.read_bytes()
    destination = temp_dir / "output.mp3"
    first = C.process_file(str(source), str(destination), tools, target_lufs=-16.5)
    assert first["status"] == "NORMALIZED", first
    first_bytes = destination.read_bytes()
    second = C.process_file(str(source), str(destination), tools, target_lufs=-20)
    assert second["status"] == "NORMALIZED", second
    assert second["output_path"] == str(temp_dir / "output (2).mp3")
    assert abs(float(second["resulting_lufs"]) + 20) <= C.NO_CHANGE_BAND_DB
    assert destination.read_bytes() == first_bytes
    assert source.read_bytes() == before


@pytest.mark.integration
def test_failed_custom_target_candidate_is_removed(generate_mp3, tools, temp_dir):
    source = generate_mp3("source.mp3", duration=1)
    before = source.read_bytes()
    destination = temp_dir / "failed.mp3"
    with patch.object(C, "verify", return_value=(False, {"metadata_preserved": False})):
        row = C.process_file(str(source), str(destination), tools, target_lufs=-16.5)
    assert row["status"] == "FAILED"
    assert row["target_lufs"] == "-16.5"
    assert not destination.exists()
    assert not list(temp_dir.glob("*.lufspot_verify_tmp"))
    assert source.read_bytes() == before
