#!/usr/bin/env python3
"""
Shared pytest fixtures and configuration for LUFSpot tests.

This module provides reusable fixtures that make writing new tests
fast and consistent. Import automatically by pytest.
"""

from __future__ import annotations

import subprocess
import sys
import tempfile
from collections.abc import Callable
from pathlib import Path

import pytest

# Add backend to path for all tests
HERE = Path(__file__).parent
BACKEND = HERE.parent / "backend"
sys.path.insert(0, str(BACKEND))

import lufspot_core as C  # noqa: E402

# ---------------------------------------------------------------------------
# Tool availability
# ---------------------------------------------------------------------------

def _tools_available() -> bool:
    """Check if ffmpeg, ffprobe, and mp3rgain are available."""
    try:
        C.find_tools()
        return True
    except C.ToolError:
        return False


# Session-scoped: tools are expensive to discover, do it once
@pytest.fixture(scope="session")
def tools():
    """Provide tool paths (ffmpeg, ffprobe, mp3rgain) for integration tests.

    Skips tests if tools are not available.
    """
    if not _tools_available():
        pytest.skip("ffmpeg/mp3rgain not available", allow_module_level=True)
    return C.find_tools()


# ---------------------------------------------------------------------------
# Temporary directory fixtures
# ---------------------------------------------------------------------------

@pytest.fixture
def temp_dir() -> Path:
    """Provide a temporary directory that's cleaned up after the test."""
    with tempfile.TemporaryDirectory(prefix="lufspot_test_") as d:
        yield Path(d)


# ---------------------------------------------------------------------------
# MP3 generation fixture
# ---------------------------------------------------------------------------

@pytest.fixture
def generate_mp3(tools, temp_dir: Path):
    """Factory fixture to generate test MP3 files.

    Usage:
        def test_something(generate_mp3):
            path = generate_mp3("test.mp3", volume=0.5, bitrate=192)
            # ... test with path
    """
    def _gen(
        name: str,
        src_filter: str = "volume=0.5",
        duration: int = 4,
        rate: int = 44100,
        bitrate: int = 192,
        cover: str | None = None,
        meta: dict | None = None,
    ) -> Path:
        path = temp_dir / name
        cmd = [
            tools["ffmpeg"], "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi",
            "-i", f"sine=frequency=440:duration={duration}:sample_rate={rate}",
        ]
        if cover is not None:
            cmd += [
                "-i", cover, "-map", "0", "-map", "1",
                "-c:a", "libmp3lame", "-b:a", f"{bitrate}k",
                "-c:v", "copy", "-id3v2_version", "3",
            ]
        else:
            cmd += [
                "-af", src_filter, "-c:a", "libmp3lame", "-b:a", f"{bitrate}k",
            ]
        if meta:
            for k, v in meta.items():
                cmd += ["-metadata", f"{k}={v}"]
        cmd += [str(path)]
        subprocess.run(cmd, check=True, env=tools["env"])
        return path

    return _gen


# ---------------------------------------------------------------------------
# Analysis cache fixture (for preview -> process optimization tests)
# ---------------------------------------------------------------------------

@pytest.fixture
def analysis_cache():
    """Empty analysis cache dict for testing cache reuse."""
    return {}


# ---------------------------------------------------------------------------
# Helper functions as fixtures
# ---------------------------------------------------------------------------

@pytest.fixture
def md5_hash() -> Callable[[Path], str]:
    """Return a function that computes MD5 hash of a file."""
    import hashlib
    def _md5(path: Path) -> str:
        h = hashlib.md5()
        with open(path, "rb") as f:
            h.update(f.read())
        return h.hexdigest()
    return _md5


@pytest.fixture
def assert_mp3_unchanged(md5_hash):
    """Assert that two MP3 files have identical content (bit-for-bit)."""
    def _assert(original: Path, modified: Path):
        assert md5_hash(original) == md5_hash(modified), "MP3 content changed unexpectedly"
    return _assert


# ---------------------------------------------------------------------------
# Pytest configuration hooks
# ---------------------------------------------------------------------------

def pytest_configure(config):
    """Register custom markers."""
    config.addinivalue_line("markers", "unit: fast tests, no external tools needed")
    config.addinivalue_line("markers", "integration: tests requiring ffmpeg/mp3rgain")
    config.addinivalue_line("markers", "slow: property-based or stress tests")
    config.addinivalue_line("markers", "requires_tools: alias for integration")


def pytest_collection_modifyitems(config, items):
    """Assign every test to a deterministic tool-free or integration tier."""
    for item in items:
        if item.get_closest_marker("integration") or item.get_closest_marker("requires_tools") or "tools" in getattr(item, "fixturenames", ()) or any(
            name in item.nodeid
            for name in ("TestIntegration", "TestPreview", "TestEdgeCases", "TestBatchStress")
        ):
            item.add_marker(pytest.mark.integration)
        else:
            item.add_marker(pytest.mark.unit)
        if "TestBatchStress" in item.nodeid or "test_many_files_batch" in item.nodeid:
            item.add_marker(pytest.mark.slow)
