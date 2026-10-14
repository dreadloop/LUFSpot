"""Exercise AppDelegate with isolated settings and assert geometry and behavior.

The temporary target-*.png images are artifacts for manual visual review,
not automatic pixel-based acceptance tests.
"""

import json
import shutil
import subprocess
import sys
import uuid
from pathlib import Path

import lufspot_core as C
import lufspot_worker as W
import pytest


@pytest.mark.integration
@pytest.mark.slow
@pytest.mark.skipif(shutil.which("clang") is None or shutil.which("xcrun") is None, reason="native tests require Xcode Command Line Tools")
@pytest.mark.skipif(sys.platform != "darwin", reason="native AppKit requires macOS")
def test_native_app_requests_review_and_large_table(tmp_path):
    sdk = subprocess.run(["xcrun", "--show-sdk-path"], capture_output=True, text=True)
    if sdk.returncode != 0:
        pytest.skip("native tests require an installed macOS SDK")
    root = Path(__file__).resolve().parents[1]
    binary = tmp_path / "lufspot-native-regressions"
    command = ["clang", "-mmacosx-version-min=14.0", "-fobjc-arc", "-Wall", "-Wextra", "-Werror", "-O2"]
    for framework in ("AppKit", "Foundation", "UniformTypeIdentifiers", "UserNotifications", "QuartzCore"):
        command += ["-framework", framework]
    compiled = subprocess.run(command + [str(root / "tests/native_app_tests.m"), "-o", str(binary)], capture_output=True, text=True)
    assert compiled.returncode == 0, compiled.stderr
    library = tmp_path / "Library/Artist/Album"
    library.mkdir(parents=True)
    (library / "track.mp3").write_bytes(b"fixture")
    (tmp_path / "published.mp3").write_bytes(b"published fixture")
    result = subprocess.run([str(binary), str(tmp_path)], capture_output=True, text=True, timeout=60)
    assert result.returncode == 0, result.stderr
    metrics = json.loads(result.stdout)
    frame_name = f"LUFSpotWindowTests.{uuid.uuid4()}"

    def window_process(phase):
        run = subprocess.run(
            [str(binary), "--window-frame", phase, frame_name, str(tmp_path)],
            capture_output=True, text=True, timeout=15,
        )
        assert run.returncode == 0, f"Window frame phase {phase!r} exited {run.returncode}: {run.stderr}"
        return json.loads(run.stdout) if run.stdout else None

    try:
        first = window_process("first")
        saved = window_process("save")
        restored = window_process("restore")
        for phase in ("corrupt", "wrong-type", "truncated", "nonfinite-screen", "overflow", "offscreen"):
            recovered = window_process(phase)
            assert recovered["width"] >= 640 and recovered["height"] >= 400
            if first["display"]:
                if phase != "offscreen":
                    assert recovered == first
                assert window_process("restore") == recovered
        if first["display"]:
            assert restored == saved
            assert first["width"] == 720
            assert saved != first
            print("Native window: separate-process persistence passed with a display")
        else:
            print("Native window: display recovery and exact frame persistence need desktop access")
    finally:
        window_process("clean")
    assert metrics["target_policy"] == {
        "default": C.TARGET_LUFS,
        "minimum": C.MIN_TARGET_LUFS,
        "maximum": C.MAX_TARGET_LUFS,
        "decimal_places": C.TARGET_DECIMAL_PLACES,
    }
    assert W._validate_request(metrics["dependency_request"])["operation"] == "check_dependencies"
    request = W._validate_request(metrics["request"])
    destinations, output = C._build_destinations(request["paths"], request["output_dir"], request["content_roots"])
    assert len(destinations) == 1
    assert Path(destinations[0][0]).resolve() == (library / "track.mp3").resolve()
    assert Path(destinations[0][1]) == Path(output) / "Artist/Album/track.mp3"
    selected = W._validate_request(metrics["selected_request"])
    assert selected["paths"] == request["paths"]
    assert set(selected["content_roots"]) == set(selected["paths"])
    assert set(selected["analysis_cache"]["entries"]) == set(selected["paths"])
    assert selected["target_lufs"] == -18.5
    selected_destinations, selected_output = C._build_destinations(
        selected["paths"], selected["output_dir"], selected["content_roots"],
    )
    assert len(selected_destinations) == 1
    assert Path(selected_destinations[0][0]).resolve() == (library / "track.mp3").resolve()
    assert Path(selected_destinations[0][1]) == Path(selected_output) / "Artist/Album/track.mp3"
    analysis = W._validate_request(metrics["analysis_selected_request"])
    assert analysis["operation"] == "analyze"
    assert len(analysis["paths"]) == 3
    assert set(analysis["content_roots"]) == set(analysis["paths"])
    assert analysis["target_lufs"] == -18.5
    assert metrics["status_measurements"] == 5000
    print(f"Native table: 5000 result updates in {metrics['large_table_seconds']:.3f}s")
