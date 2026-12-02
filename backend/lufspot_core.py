#!/usr/bin/env python3
"""
LUFSpot core normalization logic.

This module contains the entire normalization algorithm separate from any UI,
so it can be imported and tested directly. It deliberately has no macOS /
GUI dependencies.

Hard requirements honoured here:
  * No MP3 re-encoding. Gain is applied with `mp3rgain -g` which modifies the
    MP3 frame / global-gain fields losslessly (1.5 dB quantised steps).
  * Audio is only *decoded* (to PCM) for analysis and verification, never
    re-encoded back to MP3.
  * Metadata and embedded artwork are preserved (verified after each change).
  * Source files are never modified; normalized copies are written to a
    separate output tree using atomic temp-file + rename.

Performance notes:
  * File analysis and processing use concurrent.futures.ThreadPoolExecutor
    for parallelism. Audio tools run outside the GIL; decoded sample comparison
    still runs in Python. Worker count is bounded to limit resource contention.
  * _probe_all() consolidates format and metadata probes. Frame counts require
    separate probes during verification.
  * The re-encode check decodes full files at native sample rate using chunked
    streaming (64K-sample chunks) to compare every sample against the expected
    gain factor, with bounded memory.
"""

from __future__ import annotations

import atexit
import concurrent.futures
import csv
import ctypes
import errno
import hashlib
import itertools
import json
import math
import os
import re
import selectors
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass
from typing import Literal

_MODULE_DIR = os.path.dirname(os.path.abspath(__file__))
_VENDOR_DIR = os.path.join(_MODULE_DIR, "vendor")
if os.path.isdir(_VENDOR_DIR):
    sys.path.insert(0, _VENDOR_DIR)

try:
    from mutagen.apev2 import APENoHeaderError, APEv2
    from mutagen.id3 import ID3, ID3NoHeaderError
    MUTAGEN_AVAILABLE = True
except Exception:
    MUTAGEN_AVAILABLE = False

# ---------------------------------------------------------------------------
# Normalization policy and defaults
# ---------------------------------------------------------------------------

TARGET_LUFS = -14.0          # Default target (approximately Spotify "Normal")
MIN_TARGET_LUFS = -30.0
MAX_TARGET_LUFS = -5.0
TARGET_DECIMAL_PLACES = 1
PEAK_CEILING_DBTP = -1.0     # maximum allowed true peak when boosting
STEP_DB = 1.5                # display/target quantization (approximately 1.5 dB)
EXACT_STEP_DB = 20 * math.log10(2) / 4  # MP3 global gain multiplies by 2^(1/4)
MAX_STEPS = 30               # safety cap (~ +45 dB / -45 dB)
OUTPUT_FOLDER_NAME = "LUFSpot Normalized Audio"
ANALYSIS_CACHE_VERSION = 1
# A file whose measured loudness is within this distance of the selected LUFS
# target is treated as "already optimal" (do nothing). The natural
# nearest-step boundary is +/-0.75 LU (half of one 1.5 dB step); this band
# of 0.8 LU accommodates measurement precision and the exact MP3 step size.
# Large gains use a corrected nearest step if approximate 1.5 dB rounding would
# leave the result outside this band. Peak and maximum-step caps can still
# prevent reaching the target in one pass.
NO_CHANGE_BAND_DB = 0.8

# Verification tolerances
# Gain verification: 1.5 dB steps, allow small measurement noise (0.3 dB).
# This rejects off-by-one-step errors (which would be ~1.5 dB) while allowing
# normal loudness measurement variance.
GAIN_TOL_DB = 0.30
TP_TOL_DB = 0.30             # tolerance for the expected peak reduction on attenuation

# Re-encode detection: compare full decoded streams with streaming chunked
# comparison to avoid memory issues. No duration limit, native sample rate.
# Absolute tolerance for per-sample difference after gain scaling.
REENCODE_ABS_TOL = 1e-6
REENCODE_REL_TOL = 1e-4
REENCODE_CHUNK_SAMPLES = 65536

# Bitrate verification: gain changes must preserve bitrate and frame count.
# Use 0 tolerance + frame count check for robustness against ffprobe variance.
BITRATE_TOL_BPS = 0

# Maximum number of characters kept from a subprocess error message.
ERROR_SNIPPET_LEN = 600
SHORT_TOOL_TIMEOUT_SECONDS = 300

HOMEBREW_PATHS = [
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/usr/bin",
    "/bin",
    "/usr/sbin",
    "/sbin",
]

# Tags that the gain tool may legitimately add/alter; never treated as loss.
IGNORE_TAGS = {
    "encoder",
    "encoded_by",
    "mp3gain_undo",
    "mp3gain_minmax",
    "replaygain_track_gain",
    "replaygain_track_peak",
    "replaygain_album_gain",
    "replaygain_album_peak",
    "replaygain_reference_loudness",
}


@dataclass(frozen=True, slots=True)
class GainPlan:
    """Result of the gain selection decision.

    Attributes:
        ideal_gain_db: Theoretical gain (dB) to reach the selected target.
        peak_limited_max_db: Maximum positive gain (dB) allowed by true-peak ceiling.
        steps: Integer number of approximately 1.5 dB steps to apply (signed).
        internal_status: One of "ALREADY_OPTIMAL", "NORMALIZED", "PEAK_LIMITED".
        reason: Human-readable explanation of the decision.
        warnings: List of warning strings (empty if none).
        applied_reason: Past-tense reason for a published copy, when it differs.
    """
    ideal_gain_db: float
    peak_limited_max_db: float
    steps: int
    internal_status: Literal["ALREADY_OPTIMAL", "NORMALIZED", "PEAK_LIMITED"]
    reason: str
    warnings: list[str]
    applied_reason: str = ""


def resolve_status(
    plan: GainPlan,
    phase: Literal["preview", "apply"],
    apply_ok: bool = True,
    verify_ok: bool = True,
) -> str:
    """Map a GainPlan to a user-facing status code.

    Args:
        plan: The gain plan from choose_gain().
        phase: "preview" (dry-run) or "apply" (after processing).
        apply_ok: Whether the gain application succeeded (apply phase only).
        verify_ok: Whether post-apply verification succeeded (apply phase only).

    Returns:
        User-facing status string:
          Preview: READY, CAP_READY, CAP_NORMAL, NORMAL
          Apply:   NORMALIZED, CAP_NORMALIZED, ALREADY_CAP_NORMAL, ALREADY_NORMAL
          Failure: FAILED
    """
    if phase == "apply":
        if not apply_ok:
            return "FAILED"
        if not verify_ok:
            return "FAILED"

    if plan.internal_status == "ALREADY_OPTIMAL":
        return "NORMAL" if phase == "preview" else "ALREADY_NORMAL"

    if plan.internal_status == "NORMALIZED":
        return "READY" if phase == "preview" else "NORMALIZED"

    if plan.internal_status == "PEAK_LIMITED":
        if plan.steps > 0:
            return "CAP_READY" if phase == "preview" else "CAP_NORMALIZED"
        return "CAP_NORMAL" if phase == "preview" else "ALREADY_CAP_NORMAL"

    return "FAILED"


class ToolError(Exception):
    """Raised when a required external tool is missing or misbehaves."""


def _filesystem_tool_error(action, exc, *, access="unknown"):
    """Translate common filesystem failures without exposing opaque errno text."""
    if exc.errno == errno.ENOSPC:
        message = "Disk full. Free space or choose another output folder."
    elif exc.errno == errno.ENAMETOOLONG:
        message = "File path too long. Shorten the file or folder names."
    elif exc.errno in (errno.EACCES, errno.EPERM):
        if access == "input":
            message = "Cannot read the input file. Check its permissions."
        elif access == "output":
            message = "Cannot write to the output folder. Choose a writable folder."
        else:
            message = "Permission denied. Check the file and folder permissions."
    elif exc.errno == errno.EROFS:
        message = "Output drive is read-only. Choose another output folder."
    else:
        message = f"{action}: {exc}"
    if exc.errno in (errno.ENOSPC, errno.ENAMETOOLONG, errno.EACCES, errno.EPERM, errno.EROFS):
        message = f"{action}: {message}"
    return ToolError(message)


# ---------------------------------------------------------------------------
# Tool discovery
# ---------------------------------------------------------------------------

def find_tools() -> dict[str, str | dict[str, str]]:
    """Locate ffmpeg / ffprobe / mp3rgain.

    Release workers require the bundle's tools and never fall back to the host.
    Development workers search the system ``PATH`` first (so a tool
    installed by any package manager is found), with the common Homebrew
    directories kept as a macOS convenience fallback. Raises ToolError if a
    tool is missing.
    """
    env = dict(os.environ)
    if not MUTAGEN_AVAILABLE:
        remedy = ("Reinstall LUFSpot." if env.get("LUFSPOT_BUNDLED_RUNTIME") == "1"
                  else "Run ./setup.sh to rebuild the development app.")
        raise ToolError(
            "Metadata verification is unavailable. " + remedy
        )
    if env.get("LUFSPOT_BUNDLED_RUNTIME") == "1":
        tool_dir = os.path.abspath(os.path.join(_MODULE_DIR, "..", "..", "MacOS", "tools"))
        env["PATH"] = os.pathsep.join([tool_dir, "/usr/bin", "/bin"])
        bundled: dict[str, str | dict[str, str]] = {"env": env}
        for name in ("ffmpeg", "ffprobe", "mp3rgain"):
            bundled_path = os.path.join(tool_dir, name)
            if not os.path.isfile(bundled_path) or not os.access(bundled_path, os.X_OK):
                raise ToolError(f"A required component is missing or cannot run: {name}. Reinstall LUFSpot.")
            bundled[name] = bundled_path
        return bundled
    search_path = os.pathsep.join([env.get("PATH", "")] + HOMEBREW_PATHS)
    env["PATH"] = search_path
    tools: dict[str, str | dict[str, str]] = {}
    for name in ("ffmpeg", "ffprobe", "mp3rgain"):
        path = shutil.which(name, path=search_path)
        if not path:
            raise ToolError(
                "Required tool not found: %s. Install ffmpeg and mp3rgain, "
                "make sure they are on PATH, then retry." % name
            )
        tools[name] = path
    tools["env"] = env
    return tools


def _duration_timeout(duration):
    """Return a bounded minimum deadline for a full-file audio operation."""
    if isinstance(duration, (int, float)) and not isinstance(duration, bool):
        if math.isfinite(duration) and duration > 0:
            return max(SHORT_TOOL_TIMEOUT_SECONDS, int(math.ceil(duration * 2)))
    return SHORT_TOOL_TIMEOUT_SECONDS


def _max_audio_duration(*values):
    durations = [
        value for value in values
        if isinstance(value, (int, float))
        and not isinstance(value, bool)
        and math.isfinite(value)
        and value > 0
    ]
    return max(durations) if durations else None


class CancelledError(BaseException):
    """Unwind all work without turning cancellation into an ordinary failure."""


_cancelled = threading.Event()
_cancel_signal = None
_active_processes: set[subprocess.Popen] = set()
_process_lock = threading.Lock()


def _check_cancelled():
    if _cancelled.is_set():
        raise CancelledError()


def _start_process(cmd, **kwargs):
    with _process_lock:
        _check_cancelled()
        proc = subprocess.Popen(cmd, start_new_session=True, **kwargs)
        _active_processes.add(proc)
    return proc


def _stop_process(proc):
    """Stop and reap a live tool without signalling a reaped process ID."""
    if proc.poll() is not None:
        proc.wait()
        with _process_lock:
            _active_processes.discard(proc)
        return
    # Each live tool owns a process group, including children it launches.
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    except PermissionError:
        # macOS can deny a group signal after its last live member exits.
        # Reap our child before treating that denial as completed cleanup;
        # a denial for a still-running child remains an error.
        if proc.poll() is None:
            raise
    try:
        proc.wait(timeout=0.5)
    except subprocess.TimeoutExpired:
        # A timed-out wait has not reaped the group leader, so its PID still
        # belongs to this tool. Do not signal a group after a successful wait.
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        except PermissionError:
            if proc.poll() is None:
                raise
        proc.wait()
    with _process_lock:
        _active_processes.discard(proc)


def _run(tools, cmd, timeout=SHORT_TOOL_TIMEOUT_SECONDS, operation="tool", **kw):
    proc = _start_process(cmd, env=tools["env"], stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, **kw)
    deadline = time.monotonic() + timeout
    try:
        while True:
            _check_cancelled()
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise ToolError(f"{operation} timed out after {timeout} seconds")
            try:
                stdout, stderr = proc.communicate(timeout=min(0.1, remaining))
                _check_cancelled()
                return subprocess.CompletedProcess(cmd, proc.returncode, stdout, stderr)
            except subprocess.TimeoutExpired:
                continue
    finally:
        _stop_process(proc)


# ffmpeg tags messages with a component and memory address, such as
# "[mp3 @ 0x6000012c8000]", and repeats full paths. Reasons appear in the app and
# reports, so keep the message and show only file names.
_TOOL_CONTEXT = re.compile(r"\[[^\[\]]* @ 0x[0-9a-fA-F]+\]\s*")


def _tool_diagnostic(stderr, cmd=()):
    text = bytes(stderr[:ERROR_SNIPPET_LEN * 4]).decode("utf-8", "replace")
    text = _TOOL_CONTEXT.sub("", text)
    for arg in cmd:
        if isinstance(arg, str) and len(arg) > 1 and os.path.isabs(arg):
            text = text.replace(arg, os.path.basename(arg))
    lines: list[str] = []
    for line in text.splitlines():
        line = line.strip()
        if line and (not lines or lines[-1] != line):
            lines.append(line)
    return "\n".join(lines)[:ERROR_SNIPPET_LEN]


def _require_success(proc, operation):
    if proc.returncode != 0:
        snippet = _tool_diagnostic(proc.stderr, proc.args)
        raise ToolError(f"{operation} failed (exit code {proc.returncode}): {snippet}")


# ---------------------------------------------------------------------------
# Unified probe -- single ffprobe call for all metadata needs
# ---------------------------------------------------------------------------

def _safe_int(val):
    if val is None:
        return None
    try:
        return int(val)
    except (ValueError, TypeError):
        return None


def _round_half_away_from_zero(x):
    """Deterministic rounding: round-half-away-from-zero (not banker's rounding).

    Python's round() uses round-half-to-even, so round(-0.5) returns 0.
    Gain selection instead rounds halfway values away from zero.
    """
    return int(x + 0.5) if x >= 0 else int(x - 0.5)


def _probe_all(path, tools):
    """Return codec, sample rate, bitrate, duration, tags, and artwork presence."""
    cmd = [
        tools["ffprobe"], "-v", "error",
        "-show_entries", "stream=codec_name,sample_rate,bit_rate,codec_type,disposition,attached_pic:format=duration:format_tags",
        "-show_format",
        "-of", "json", path,
    ]
    proc = _run(tools, cmd, operation="Audio probe")
    _require_success(proc, "Audio probe")
    if proc.stderr.strip():
        raise ToolError("Audio probe reported errors: " + _tool_diagnostic(proc.stderr, cmd))
    try:
        data = json.loads(proc.stdout.decode("utf-8", "replace"))
    except json.JSONDecodeError as exc:
        raise ToolError("ffprobe returned invalid JSON: %s" % exc) from exc
    streams = data.get("streams", [])
    audio = None
    has_artwork = False
    for s in streams:
        if s.get("codec_type") == "audio" and audio is None:
            audio = s
            disp = s.get("disposition", {})
            if disp.get("attached_pic") == 1 or s.get("attached_pic") == 1:
                has_artwork = True
        elif s.get("codec_type") == "video":
            has_artwork = True
    fmt = data.get("format") or {}
    fmt_tags = fmt.get("tags") or {}
    duration: float | None
    try:
        duration = float(str(fmt.get("duration")))
        if not math.isfinite(duration) or duration <= 0:
            duration = None
    except (TypeError, ValueError):
        duration = None
    return {
        "codec": (audio or {}).get("codec_name"),
        "sample_rate": _safe_int(audio.get("sample_rate")) if audio else None,
        "bit_rate": _safe_int(audio.get("bit_rate")) if audio else None,
        "duration": duration,
        "tags": {k.lower(): v for k, v in fmt_tags.items()},
        "has_artwork": has_artwork,
    }


# ---------------------------------------------------------------------------
# Analysis (audio is decoded to PCM only for measurement)
# ---------------------------------------------------------------------------

def measure_integrated_lufs(path, tools, duration=None):
    """Integrated loudness (LUFS) via ffmpeg's BS.1770 loudnorm (analysis)."""
    cmd = [
        tools["ffmpeg"], "-hide_banner", "-nostats", "-i", path,
        "-af", "loudnorm=print_format=json", "-f", "null", "-",
    ]
    proc = _run(
        tools, cmd, timeout=_duration_timeout(duration),
        operation="Loudness analysis",
    )
    if proc.returncode != 0:
        snippet = _tool_diagnostic(proc.stderr, cmd)
        raise ToolError(
            "Loudness analysis failed (exit code %d): %s" % (proc.returncode, snippet)
        )
    text = proc.stderr.decode("utf-8", "replace")
    m = re.search(r'"input_i"\s*:\s*"([-\d.eE+inf]+)"', text, re.IGNORECASE)
    if not m:
        raise ToolError("Loudness analysis returned no measurement.")
    value = m.group(1).lower()
    if value in ("inf", "-inf", "nan"):
        raise ToolError("Loudness could not be measured. The file may be silent.")
    measured = float(value)
    if not math.isfinite(measured):
        raise ToolError("Loudness analysis returned an invalid measurement.")
    return measured


def measure_true_peak(path, tools, mult=4, sr=None, duration=None):
    """Independent true-peak estimate: oversample then measure peak.

    This is intentionally a *different* ffmpeg code path from the loudnorm
    integrated-loudness measurement, so the two numbers are independent.

    *mult* is the oversampling factor (default 4 for ITU-R BS.1770 compliance).
    4x oversampling at 48 kHz yields 192 kHz, sufficient for inter-sample
    true-peak detection within the ±0.3 dB verification tolerance.

    If *sr* (sample rate) is already known, pass it to avoid an extra
    ffprobe call.
    """
    if sr is None:
        cmd = [
            tools["ffprobe"], "-v", "error",
            "-show_entries", "stream=sample_rate",
            "-select_streams", "a:0", "-of", "csv=p=0", path,
        ]
        proc = _run(tools, cmd, operation="Sample-rate probe")
        _require_success(proc, "Sample-rate probe")
        out = proc.stdout.decode().strip()
        if not out:
            raise ToolError("Could not read the sample rate.")
        sr = int(out.splitlines()[0])
    osr = sr * mult
    cmd = [
        tools["ffmpeg"], "-hide_banner", "-nostats", "-i", path,
        "-af", "aresample=%d,aformat=sample_fmts=fltp,astats=metadata=1" % osr, "-f", "null", "-",
    ]
    proc = _run(
        tools, cmd, timeout=_duration_timeout(duration),
        operation="True-peak analysis",
    )
    _require_success(proc, "True-peak analysis")
    text = proc.stderr.decode("utf-8", "replace")

    peaks = re.findall(r"Peak level dB:\s*([-\d.eE+inf]+)", text)
    if not peaks:
        raise ToolError("True-peak analysis returned no measurement.")

    # astats reports cumulative per-channel and overall peaks at end of stream.
    value = max(float(p) for p in peaks)
    if math.isinf(value) or math.isnan(value):
        # No finite measurement means the verification cannot be trusted.
        raise ToolError("True peak could not be measured.")
    return value


def analyze(path, tools, _probed_info=None):
    """Return dict: ok, integrated_lufs, true_peak_dbtp, error, probe_info.

    If *_probed_info* (from ``_probe_all``) is supplied, its sample_rate
    is reused for the true-peak measurement, saving one ffprobe call.
    """
    try:
        info = _probed_info or _probe_all(path, tools)
        if info.get("codec") != "mp3":
            raise ToolError("The file does not contain MP3 audio.")
        sr = info["sample_rate"]
        duration = info.get("duration")
        lufs = measure_integrated_lufs(path, tools, duration=duration)
        tp = measure_true_peak(path, tools, sr=sr, duration=duration)
        return {
            "ok": True,
            "integrated_lufs": lufs,
            "true_peak_dbtp": tp,
            "error": None,
            "probe_info": info,
        }
    except Exception as exc:  # noqa: BLE001 - want any analysis failure captured
        error = (_filesystem_tool_error("Could not analyze the file", exc,
                 access="input" if exc.filename == path else "unknown")
                 if isinstance(exc, OSError) else exc)
        return {
            "ok": False,
            "integrated_lufs": None,
            "true_peak_dbtp": None,
            "error": str(error),
            "probe_info": None,
        }


def _sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            _check_cancelled()
            digest.update(chunk)
    return digest.hexdigest()


def input_fingerprint(path):
    """Return a stable identity for safely reusing expensive analysis."""
    canonical = os.path.realpath(path)
    stat = os.stat(canonical)
    digest = _sha256(canonical)
    after = os.stat(canonical)
    if (stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns) != (
        after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns
    ) or os.path.realpath(path) != canonical:
        raise ToolError("The input file changed while it was being checked. Analyze it again.")
    return {
        "canonical_path": canonical,
        "size": stat.st_size,
        "mtime_ns": stat.st_mtime_ns,
        "sha256": digest,
    }


def make_analysis_cache_entry(path, analysis):
    """Build the versioned cache entry shared by the worker and AppKit."""
    return {
        "fingerprint": analysis.get("_fingerprint") or input_fingerprint(path),
        "analysis": {
            "ok": bool(analysis.get("ok")),
            "integrated_lufs": analysis.get("integrated_lufs"),
            "true_peak_dbtp": analysis.get("true_peak_dbtp"),
            "error": analysis.get("error"),
            "probe_info": analysis.get("probe_info"),
        },
    }


def validate_analysis_cache_document(cache):
    """Return whether *cache* is a complete versioned analysis-cache document."""
    if not isinstance(cache, dict) or cache.get("version") != ANALYSIS_CACHE_VERSION:
        return False
    entries = cache.get("entries")
    if not isinstance(entries, dict):
        return False
    for path, entry in entries.items():
        if not isinstance(path, str) or not os.path.isabs(path) or not isinstance(entry, dict):
            return False
        fingerprint = entry.get("fingerprint")
        analysis = entry.get("analysis")
        if not isinstance(fingerprint, dict) or not isinstance(analysis, dict):
            return False
        if not all(key in fingerprint for key in ("canonical_path", "size", "mtime_ns", "sha256")):
            return False
        if not isinstance(fingerprint["canonical_path"], str) or not os.path.isabs(fingerprint["canonical_path"]):
            return False
        if os.path.realpath(path) != fingerprint["canonical_path"]:
            return False
        if not isinstance(fingerprint["size"], int) or isinstance(fingerprint["size"], bool):
            return False
        if fingerprint["size"] < 0:
            return False
        if not isinstance(fingerprint["mtime_ns"], int) or isinstance(fingerprint["mtime_ns"], bool):
            return False
        if fingerprint["mtime_ns"] < 0:
            return False
        if not isinstance(fingerprint["sha256"], str) or not re.fullmatch(
            r"[0-9a-f]{64}", fingerprint["sha256"]
        ):
            return False
        if not isinstance(analysis.get("ok"), bool):
            return False
        if analysis["ok"]:
            integrated_lufs = analysis.get("integrated_lufs")
            true_peak_dbtp = analysis.get("true_peak_dbtp")
            if isinstance(integrated_lufs, bool) or not isinstance(integrated_lufs, (int, float)):
                return False
            if isinstance(true_peak_dbtp, bool) or not isinstance(true_peak_dbtp, (int, float)):
                return False
            if not math.isfinite(integrated_lufs):
                return False
            if not math.isfinite(true_peak_dbtp):
                return False
            if not isinstance(analysis.get("probe_info"), dict):
                return False
    return True


def cached_analysis_for(path, cache, *, current_fingerprint=None):
    """Return cached analysis only when the current input is byte-identical."""
    if not isinstance(cache, dict):
        return None
    canonical = os.path.realpath(path)
    entry = cache.get(canonical) or cache.get(path)
    if not isinstance(entry, dict):
        return None
    fingerprint = entry.get("fingerprint")
    analysis = entry.get("analysis")
    if not isinstance(fingerprint, dict) or not isinstance(analysis, dict):
        return None
    try:
        stat = os.stat(canonical)
        if (fingerprint.get("canonical_path") != canonical
                or fingerprint.get("size") != stat.st_size
                or fingerprint.get("mtime_ns") != stat.st_mtime_ns):
            return None
        if fingerprint != (current_fingerprint if current_fingerprint is not None else input_fingerprint(path)):
            return None
    except (OSError, ToolError):
        return None
    required = ("ok", "integrated_lufs", "true_peak_dbtp", "probe_info")
    if not all(key in analysis for key in required) or not analysis.get("ok"):
        return None
    probe = analysis["probe_info"]
    if not isinstance(probe, dict) or probe.get("codec") != "mp3":
        return None
    return analysis


# ---------------------------------------------------------------------------
# Gain selection
# ---------------------------------------------------------------------------

def validate_target_lufs(target_lufs):
    """Validate a target without silently rounding or accepting JSON booleans."""
    scale = 10 ** TARGET_DECIMAL_PLACES
    if (not isinstance(target_lufs, (int, float)) or isinstance(target_lufs, bool)
            or not MIN_TARGET_LUFS <= target_lufs <= MAX_TARGET_LUFS
            or not math.isfinite(target_lufs)
            or not math.isclose(target_lufs * scale, round(target_lufs * scale), abs_tol=1e-9,
                                rel_tol=0)):
        raise ValueError("Enter a target from -30 to -5 LUFS with at most one decimal place.")
    return float(target_lufs)


def _within_no_change_band(gain):
    # Decimal measurements such as -14.8 must include the 0.8 dB boundary
    # despite binary floating-point subtraction error.
    return abs(gain) <= NO_CHANGE_BAND_DB or math.isclose(
        abs(gain), NO_CHANGE_BAND_DB, rel_tol=0, abs_tol=1e-9,
    )


def _target_gain_steps(gain):
    steps = _round_half_away_from_zero(gain / STEP_DB)
    # Preserve the established approximate rounding except where the exact
    # multiplier would require another normalization pass to correct it.
    if not _within_no_change_band(gain - steps * EXACT_STEP_DB):
        steps = _round_half_away_from_zero(gain / EXACT_STEP_DB)
    return max(-MAX_STEPS, min(MAX_STEPS, steps))


def choose_gain(integrated_lufs, true_peak_dbtp, target_lufs=TARGET_LUFS):
    """Decide the lossless MP3 gain step.

    Returns a GainPlan with:
        ideal_gain_db        theoretical gain to hit the selected target
        peak_limited_max_db  largest *positive* gain allowed by true-peak rule
        steps                integer number of 1.5 dB steps (signed)
        internal_status      one of "ALREADY_OPTIMAL", "NORMALIZED", "PEAK_LIMITED"
        reason               human readable explanation
        warnings             list of warning strings
    """
    target_lufs = validate_target_lufs(target_lufs)
    if not isinstance(integrated_lufs, (int, float)) or isinstance(integrated_lufs, bool):
        raise ValueError("The loudness measurement is invalid.")
    if not math.isfinite(integrated_lufs):
        raise ValueError("The loudness measurement is invalid.")
    if not isinstance(true_peak_dbtp, (int, float)) or isinstance(true_peak_dbtp, bool):
        raise ValueError("The true-peak measurement is invalid.")
    if math.isnan(true_peak_dbtp) or true_peak_dbtp == float("inf"):
        raise ValueError("The true-peak measurement is invalid.")

    # An unavailable peak cannot establish whether a boost is safe.
    # Reject any positive gain (boosting) to avoid massive unsafe amplification.
    # Attenuation still obeys the same per-pass MAX_STEPS cap as measured audio.
    if true_peak_dbtp == float("-inf") or math.isinf(true_peak_dbtp):
        ideal = target_lufs - integrated_lufs
        warnings = []
        if ideal > 0:
            warnings.append("True peak could not be measured. No boost will be applied.")
        steps = 0 if ideal >= 0 else _target_gain_steps(ideal)
        return GainPlan(
            ideal_gain_db=ideal,
            peak_limited_max_db=0.0,
            steps=steps,
            internal_status=("PEAK_LIMITED" if ideal > 0 else
                             "ALREADY_OPTIMAL" if steps == 0 else "NORMALIZED"),
            reason="True peak could not be measured.",
            warnings=warnings,
        )

    ideal = target_lufs - integrated_lufs
    peak_limited_max = PEAK_CEILING_DBTP - true_peak_dbtp
    warnings = []

    # Already close enough to target -> do not rewrite (idempotency + the
    # approximately-target tolerance).
    if _within_no_change_band(ideal):
        return GainPlan(
            ideal_gain_db=ideal,
            peak_limited_max_db=peak_limited_max,
            steps=0,
            internal_status="ALREADY_OPTIMAL",
            reason="within %.1f dB of %g LUFS target; no change needed"
                   % (NO_CHANGE_BAND_DB, target_lufs),
            warnings=warnings,
        )

    # Bound the requested gain so a pathological file cannot drive mp3rgain
    # into clamping/wrapping surprises.
    desired = ideal
    if desired > MAX_STEPS * STEP_DB:
        warnings.append("Required boost: %.1f dB. Per-run limit: %.1f dB."
                        % (desired, MAX_STEPS * STEP_DB))
        desired = MAX_STEPS * STEP_DB
    elif desired < -MAX_STEPS * STEP_DB:
        warnings.append("Required reduction: %.1f dB. Per-run limit: %.1f dB."
                        % (abs(desired), MAX_STEPS * STEP_DB))
        desired = -MAX_STEPS * STEP_DB

    if desired <= 0:
        # Attenuation (or no change). Attenuation can never violate the peak
        # rule, so we simply pick the 1.5 dB step closest to the target.
        # Use deterministic rounding (half-away-from-zero) to avoid banker's
        # rounding ambiguity at exact half-step boundaries.
        steps = _target_gain_steps(desired)
        if steps == 0:
            return GainPlan(
                ideal_gain_db=ideal,
                peak_limited_max_db=peak_limited_max,
                steps=steps,
                internal_status="ALREADY_OPTIMAL",
                reason=("within %.2f dB of target; no gain step needed"
                        % (STEP_DB / 2)),
                warnings=warnings,
            )
        return GainPlan(
            ideal_gain_db=ideal,
            peak_limited_max_db=peak_limited_max,
            steps=steps,
            internal_status="NORMALIZED",
            reason=("Reduce by %.1f dB toward %g LUFS."
                    % (abs(steps * STEP_DB), target_lufs)),
            warnings=warnings,
            applied_reason=("Reduced by %.1f dB toward %g LUFS."
                            % (abs(steps * STEP_DB), target_lufs)),
        )

    # Positive gain requested -> peak safety dominates.
    if peak_limited_max < EXACT_STEP_DB:
        # Even a single +1.5 dB step would push past the -1 dBTP ceiling.
        if peak_limited_max <= 0:
            reason = ("True peak: %+.1f dBTP. At or above the -1 dBTP ceiling, "
                      "so no boost will be applied." % true_peak_dbtp)
        else:
            reason = ("Safe boost limit: %.2f dB. "
                      "No gain step fits within the -1 dBTP ceiling." % peak_limited_max)
        return GainPlan(
            ideal_gain_db=ideal,
            peak_limited_max_db=peak_limited_max,
            steps=0,
            internal_status="PEAK_LIMITED",
            reason=reason,
            warnings=warnings,
        )

    max_steps = int(math.floor(peak_limited_max / EXACT_STEP_DB))
    desired_steps = _target_gain_steps(desired)
    steps = min(desired_steps, max_steps)

    if steps <= 0:
        return GainPlan(
            ideal_gain_db=ideal,
            peak_limited_max_db=peak_limited_max,
            steps=steps,
            internal_status="ALREADY_OPTIMAL",
            reason="within %.2f dB of target; no gain step needed" % (STEP_DB / 2),
            warnings=warnings,
        )
    if desired_steps > max_steps:
        return GainPlan(
            ideal_gain_db=ideal,
            peak_limited_max_db=peak_limited_max,
            steps=steps,
            internal_status="PEAK_LIMITED",
            reason=("Boost limited to %+.1f dB by the -1 dBTP ceiling "
                    "(requested %+.1f dB)." % (steps * STEP_DB, desired)),
            warnings=warnings,
        )
    return GainPlan(
        ideal_gain_db=ideal,
        peak_limited_max_db=peak_limited_max,
        steps=steps,
        internal_status="NORMALIZED",
        reason=("Boost by %+.1f dB toward %g LUFS." % (steps * STEP_DB, target_lufs)),
        warnings=warnings,
        applied_reason=("Boosted by %+.1f dB toward %g LUFS." % (steps * STEP_DB, target_lufs)),
    )


# ---------------------------------------------------------------------------
# Lossless gain application (never re-encodes)
# ---------------------------------------------------------------------------

# Temporary ownership spans copying, gain application and verification.
# Cancellation first unwinds workers and reaps tools; final cleanup retries
# any owned paths that could not be removed during ordinary unwinding.
_inflight_tmps: set[str] = set()
_inflight_lock = threading.Lock()


def _register_tmp(path):
    with _inflight_lock:
        _inflight_tmps.add(path)


def _unregister_tmp(path):
    with _inflight_lock:
        _inflight_tmps.discard(path)


def cleanup_inflight_tmps(signum=None, frame=None):
    """Signals only request cancellation; ordinary unwinding owns cleanup."""
    global _cancel_signal
    if signum is not None:
        _cancel_signal = signum
        _cancelled.set()
        return
    with _process_lock:
        processes = list(_active_processes)
    for proc in processes:
        _stop_process(proc)
    _cleanup_owned_tmps()


def _cleanup_owned_tmps():
    with _inflight_lock:
        for path in list(_inflight_tmps):
            try:
                os.unlink(path)
            except FileNotFoundError:
                pass
            except OSError:
                continue  # Retain ownership for a later cleanup attempt.
            _inflight_tmps.discard(path)


def _finish_cancellation():
    if _cancel_signal is not None:
        cleanup_inflight_tmps()
        signal.signal(_cancel_signal, signal.SIG_DFL)
        os.kill(os.getpid(), _cancel_signal)
    else:
        _cleanup_owned_tmps()


def install_signal_handlers():
    """Install worker cleanup handlers without changing embedders at import time."""
    signal.signal(signal.SIGTERM, cleanup_inflight_tmps)
    signal.signal(signal.SIGINT, cleanup_inflight_tmps)
    atexit.unregister(_finish_cancellation)
    atexit.register(_finish_cancellation)


def _copy_input(src, dst):
    """Copy bytes in bounded chunks so cancellation can interrupt large inputs."""
    with open(src, "rb") as source, open(dst, "wb") as target:
        while True:
            _check_cancelled()
            chunk = source.read(1024 * 1024)
            if not chunk:
                break
            target.write(chunk)
    shutil.copystat(src, dst)


def apply_lossless_gain(src, dst, steps, tools):
    """Prepare a gain-adjusted candidate without modifying the source.

    Replace the caller-owned candidate at dst only after mp3rgain succeeds.
    The caller must verify the candidate before publishing it.
    """
    _check_cancelled()
    dst_dir = os.path.dirname(dst) or "."
    try:
        os.makedirs(dst_dir, exist_ok=True)
    except OSError as exc:
        raise _filesystem_tool_error("Could not create the output folder", exc, access="output") from exc

    try:
        fd, tmp = tempfile.mkstemp(suffix=".lufspot_tmp", dir=dst_dir)
        os.close(fd)
    except OSError as exc:
        raise _filesystem_tool_error("Could not create a temporary file", exc, access="output") from exc

    _register_tmp(tmp)
    try:
        try:
            _copy_input(src, tmp)
        except OSError as exc:
            raise _filesystem_tool_error(
                "Could not copy the input file", exc,
                access="input" if exc.filename == src else "output" if exc.filename == tmp else "unknown",
            ) from exc
        cmd = [tools["mp3rgain"], "-g", str(int(steps)), "-p", tmp]
        proc = _run(tools, cmd, operation="Gain adjustment")
        if proc.returncode != 0:
            raise ToolError(
                "mp3rgain failed: " + _tool_diagnostic(proc.stderr, cmd)
            )
        if not os.path.exists(tmp):
            raise ToolError("mp3rgain produced no output")
        _check_cancelled()
        os.replace(tmp, dst)
    finally:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            _unregister_tmp(tmp)
        except OSError:
            # Preserve ownership and the original failure for cleanup retry.
            pass
        else:
            _unregister_tmp(tmp)
    return True


# ---------------------------------------------------------------------------
# Verification
# ---------------------------------------------------------------------------




def _decode_raw_stream(path, tools, duration=None):
    """Decode full audio to raw float32 PCM at native sample rate, yielding chunks.

    Yields bytes containing float32 little-endian samples (4 bytes per sample
    per channel).
    """
    cmd = [
        tools["ffmpeg"], "-hide_banner", "-loglevel", "error", "-i", path,
        "-f", "f32le", "-acodec", "pcm_f32le", "-",
    ]
    proc = _start_process(
        cmd, env=tools["env"], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        bufsize=0,
    )
    if proc.stdout is None:
        raise ToolError("decode failed (no stdout)")
    stderr_buffer = bytearray()

    def drain_stderr():
        if proc.stderr is None:
            return
        while True:
            data = proc.stderr.read(8192)
            if not data:
                return
            remaining = ERROR_SNIPPET_LEN - len(stderr_buffer)
            if remaining > 0:
                stderr_buffer.extend(data[:remaining])

    stderr_thread = threading.Thread(target=drain_stderr, daemon=True)
    stderr_thread.start()

    # Read and yield chunks of REENCODE_CHUNK_SAMPLES samples.
    bytes_per_sample = 4
    chunk_size = REENCODE_CHUNK_SAMPLES * bytes_per_sample
    deadline_seconds = _duration_timeout(duration)
    deadline = time.monotonic() + deadline_seconds
    selector = selectors.DefaultSelector()
    selector.register(proc.stdout, selectors.EVENT_READ)
    pending = bytearray()
    try:
        stdout_open = True
        while stdout_open:
            _check_cancelled()
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise ToolError(
                    f"decoded-audio verification timed out after {deadline_seconds} seconds"
                )
            events = selector.select(timeout=min(0.25, remaining))
            if not events:
                if proc.poll() is not None:
                    data = os.read(proc.stdout.fileno(), chunk_size)
                    if data:
                        pending.extend(data)
                    stdout_open = False
                continue
            data = os.read(proc.stdout.fileno(), chunk_size)
            if not data:
                stdout_open = False
            else:
                pending.extend(data)
                while len(pending) >= chunk_size:
                    yield bytes(pending[:chunk_size])
                    del pending[:chunk_size]
        if pending:
            yield bytes(pending)
        remaining = max(0.01, deadline - time.monotonic())
        proc.wait(timeout=remaining)
        stderr_thread.join(timeout=1)
        if proc.returncode != 0 or stderr_buffer:
            raise ToolError("decode failed: " + _tool_diagnostic(stderr_buffer, cmd))
    except subprocess.TimeoutExpired as exc:
        raise ToolError(
            f"decoded-audio verification timed out after {deadline_seconds} seconds"
        ) from exc
    finally:
        selector.close()
        _stop_process(proc)
        proc.stdout.close()
        if proc.stderr is not None:
            proc.stderr.close()
        stderr_thread.join(timeout=1)


def _get_sample_rate(path, tools):
    """Get the native sample rate of an audio file."""
    cmd = [
        tools["ffprobe"], "-v", "error",
        "-show_entries", "stream=sample_rate",
        "-select_streams", "a:0", "-of", "csv=p=0", path,
    ]
    proc = _run(tools, cmd, operation="Sample-rate probe")
    _require_success(proc, "Sample-rate probe")
    out = proc.stdout.decode().strip()
    if not out:
        raise ToolError("Could not read the sample rate.")
    return int(out.splitlines()[0])


def no_reencode_detected(original, result, expected_gain_db, tools, duration=None, *, sample_rates=None):
    """Confirm the change is pure multiplicative gain, i.e. no re-encode.

    Returns True if no re-encode detected, False if re-encode detected,
    or None if the check could not be completed (e.g. I/O error).

    Uses streaming chunked comparison to avoid loading full decoded audio
    into memory. Compares at native sample rate (no resampling).
    """
    try:
        orig_sr, result_sr = sample_rates if sample_rates is not None else (
            _get_sample_rate(original, tools), _get_sample_rate(result, tools),
        )
        if orig_sr != result_sr:
            return False  # Sample rate change = re-encode
        # This API accepts the nominal gain shown in reports. Recover the
        # integer step count to compare the exact MP3 multiplier.
        g = 2 ** (expected_gain_db / STEP_DB / 4.0)
        sample_count = 0
        orig_stream = _decode_raw_stream(original, tools, duration=duration)
        result_stream = _decode_raw_stream(result, tools, duration=duration)
        try:
            for a_chunk, b_chunk in itertools.zip_longest(
                orig_stream, result_stream, fillvalue=None
            ):
                if a_chunk is None or b_chunk is None:
                    return False
                if len(a_chunk) != len(b_chunk) or len(a_chunk) % 4:
                    return False
                a_floats = struct.iter_unpack("<f", a_chunk)
                b_floats = struct.iter_unpack("<f", b_chunk)
                for (a,), (b,) in zip(a_floats, b_floats, strict=True):
                    if not math.isfinite(a) or not math.isfinite(b):
                        return False
                    expected = a * g
                    if abs(b - expected) > REENCODE_ABS_TOL + REENCODE_REL_TOL * abs(expected):
                        return False
                    sample_count += 1
        finally:
            for stream in (orig_stream, result_stream):
                close = getattr(stream, "close", None)
                if close is not None:
                    close()
        return sample_count > 0
    except Exception:  # noqa: BLE001
        return None


def _get_frame_count(path, tools):
    """Get MP3 frame count using ffprobe."""
    cmd = [
        tools["ffprobe"], "-v", "error",
        "-show_entries", "packet=size",
        "-select_streams", "a:0", "-of", "csv=p=0", path,
    ]
    proc = _run(tools, cmd, operation="Frame-count probe")
    _require_success(proc, "Frame-count probe")
    lines = [line.rstrip(",") for line in proc.stdout.decode().strip().splitlines()]
    if not lines or any(not line.isdigit() or int(line) <= 0 for line in lines):
        raise ToolError("Could not verify the MP3 frame count: invalid packet sizes.")
    return len(lines)


def _compare_other_metadata(original, result):
    """Preserve APE values (including binary artwork) and the raw ID3v1 tag."""
    def read(path):
        try:
            ape = APEv2(path)
            values = {key.lower(): value for key, value in ape.items()
                      if key.lower() not in IGNORE_TAGS}
        except APENoHeaderError:
            values = {}
        with open(path, "rb") as source:
            source.seek(0, os.SEEK_END)
            size = source.tell()
            source.seek(max(0, size - 128))
            tail = source.read()
        return values, tail if len(tail) == 128 and tail.startswith(b"TAG") else None

    return read(original) == read(result)


def _compare_id3_frames(original, result):
    """Compare ID3 frames between original and result using mutagen.

    Returns (ok, missing_frames, changed_frames) where:
    - ok: True if all non-ignored frames match
    - missing_frames: list of frame IDs present in original but not in result
    - changed_frames: list of frame IDs where content differs or was added
    """
    if not MUTAGEN_AVAILABLE:
        return False, ["metadata verifier unavailable"], []

    try:
        orig_id3 = ID3(original)
    except ID3NoHeaderError:
        orig_id3 = None
    try:
        result_id3 = ID3(result)
    except ID3NoHeaderError:
        result_id3 = None

    if not _compare_other_metadata(original, result):
        return False, [], ["APEv2 or ID3v1 metadata changed"]
    if orig_id3 is None and result_id3 is None:
        return True, [], []
    if orig_id3 is None or result_id3 is None:
        return False, ["ID3 header missing"], []

    # Frames that are allowed to change (gain/ReplayGain tags, encoder info)
    ignore_frame_ids = {
        "TXXX:mp3gain_undo",
        "TXXX:mp3gain_minmax",
        "TXXX:replaygain_track_gain",
        "TXXX:replaygain_track_peak",
        "TXXX:replaygain_album_gain",
        "TXXX:replaygain_album_peak",
        "TXXX:replaygain_reference_loudness",
        "TSSE",  # Software/Hardware and settings used for encoding
        "TENC",  # Encoded by
    }

    orig_frames = {}
    for frame in orig_id3.values():
        key = frame.HashKey
        orig_frames[key] = frame

    result_frames = {}
    for frame in result_id3.values():
        key = frame.HashKey
        result_frames[key] = frame

    missing = []
    changed = []
    if orig_id3.unknown_frames != result_id3.unknown_frames:
        changed.append("unknown ID3 frames")
    for frame_id, orig_frame in orig_frames.items():
        if frame_id in ignore_frame_ids:
            continue
        if frame_id not in result_frames:
            missing.append(frame_id)
        else:
            result_frame = result_frames[frame_id]
            # Mutagen frame equality compares only selected fields (e.g. APIC
            # image bytes or SYLT text). Compare complete serialized payloads,
            # including MIME, picture type, timestamps and nested frames.
            try:
                payloads_match = orig_frame._writeData() == result_frame._writeData()
            except Exception as exc:  # noqa: BLE001
                raise ToolError(f"Could not verify ID3 frame {frame_id}: {exc}") from exc
            if not payloads_match:
                changed.append(frame_id)

    # Also check for unexpected new frames (not in original, not ignored)
    for frame_id in result_frames:
        if frame_id not in orig_frames and frame_id not in ignore_frame_ids:
            changed.append(frame_id)

    ok = len(missing) == 0 and len(changed) == 0
    return ok, missing, changed


def verify(original, result, plan, tools, original_probe=None):
    """Run all post-change checks. Returns (ok, checks_dict).

    If *original_probe* is provided from analysis, reuse it for the original
    file's format checks. Probe and measure the candidate independently.
    """
    checks = {}

    o_probe = original_probe or _probe_all(original, tools)
    r_probe = _probe_all(result, tools)

    checks["codec_mp3"] = (r_probe.get("codec") == "mp3")
    checks["sample_rate_same"] = (
        r_probe.get("sample_rate") == o_probe.get("sample_rate")
        and r_probe.get("sample_rate") is not None
    )

    # Bitrate: exact match (0 tolerance) + frame count must match
    o_bitrate = o_probe.get("bit_rate")
    r_bitrate = r_probe.get("bit_rate")
    bitrate_match = (
        o_bitrate is not None
        and r_bitrate is not None
        and abs(r_bitrate - o_bitrate) <= BITRATE_TOL_BPS
    )
    # Frame count check: lossless gain must not add/remove frames
    o_frames = _get_frame_count(original, tools)
    r_frames = _get_frame_count(result, tools)
    frame_count_match = (o_frames == r_frames) and o_frames > 0
    checks["bitrate_same"] = bitrate_match and frame_count_match
    checks["frame_count_same"] = frame_count_match

    a = analyze(result, tools, _probed_info=r_probe)
    checks["reanalyze_ok"] = a["ok"]
    if a["ok"]:
        expected = plan["steps"] * EXACT_STEP_DB
        actual = a["integrated_lufs"] - plan["orig_lufs"]
        checks["gain_matches"] = abs(actual - expected) <= GAIN_TOL_DB
        if plan["steps"] > 0:
            checks["true_peak_safe"] = a["true_peak_dbtp"] <= PEAK_CEILING_DBTP
        else:
            original_tp = plan.get("orig_tp")
            checks["true_peak_safe"] = (
                original_tp is not None and math.isfinite(original_tp)
                and abs(a["true_peak_dbtp"] - original_tp - expected) <= TP_TOL_DB
            )
        checks["resulting_lufs"] = a["integrated_lufs"]
        checks["resulting_tp"] = a["true_peak_dbtp"]
    else:
        checks["gain_matches"] = False
        checks["true_peak_safe"] = False
        checks["resulting_lufs"] = None
        checks["resulting_tp"] = None

    # Full supported-tag comparison is mandatory; ffprobe cannot establish
    # preservation of binary artwork, unknown ID3 frames or APE values.
    if MUTAGEN_AVAILABLE:
        meta_ok, missing_frames, changed_frames = _compare_id3_frames(original, result)
        checks["metadata_ok"] = meta_ok
        checks["metadata_missing_frames"] = missing_frames
        checks["metadata_changed_frames"] = changed_frames
    else:
        checks["metadata_ok"] = False
        checks["metadata_missing_frames"] = ["metadata verifier unavailable"]

    reencode = no_reencode_detected(
        original, result, plan["steps"] * STEP_DB, tools,
        duration=_max_audio_duration(o_probe.get("duration"), r_probe.get("duration")),
        sample_rates=(o_probe.get("sample_rate"), r_probe.get("sample_rate")),
    )
    checks["no_reencode"] = reencode is True

    ok = all([
        checks["codec_mp3"],
        checks["sample_rate_same"],
        checks["bitrate_same"],
        checks["frame_count_same"],
        checks["reanalyze_ok"],
        checks["gain_matches"],
        checks["true_peak_safe"],
        checks["metadata_ok"],
        checks["no_reencode"],
    ])
    return ok, checks


# ---------------------------------------------------------------------------
# File / path orchestration
# ---------------------------------------------------------------------------

def _blank_row(input_path, output_path, target_lufs=TARGET_LUFS):
    target_lufs = validate_target_lufs(target_lufs)
    return {
        "target_lufs": "%g" % target_lufs,
        "input_path": input_path,
        "output_path": output_path if output_path else "",
        "original_lufs": "",
        "original_tp": "",
        "ideal_gain_db": "",
        "peak_limited_max_gain_db": "",
        "actual_mp3_gain_db": "",
        "resulting_lufs": "",
        "resulting_tp": "",
        "status": "",
        "reason": "",
        "warnings": "",
    }


def _failed_row(src, error, target_lufs=TARGET_LUFS):
    """Build a report row marking a file as failed with the given error."""
    row = _blank_row(src, None, target_lufs)
    row["status"] = "FAILED"
    row["warnings"] = str(error)
    return row


def _validate_and_plan(src, dst, tools, analysis_cache=None, target_lufs=TARGET_LUFS):
    """Shared validation, analysis, and gain planning for process/preview.

    Returns ``(row, analysis, plan, warn)`` on success where *row* has the
    common fields filled in.  On early failure (non-MP3, missing file,
    analysis error) returns ``(row, None, None, None)`` with *row*'s status
    already set.

    *analysis_cache* maps input paths to fingerprinted entries. Reuse always
    requires a matching stat and SHA-256 fingerprint.
    """
    target_lufs = validate_target_lufs(target_lufs)
    row = _blank_row(src, dst, target_lufs)
    if not src.lower().endswith(".mp3"):
        row["status"] = "SKIPPED_NOT_MP3"
        row["warnings"] = "The filename does not end in .mp3."
        return row, None, None, None
    if not os.path.isfile(src):
        row["status"] = "SKIPPED_NOT_FOUND"
        row["warnings"] = "The input file is missing or is not a regular file."
        return row, None, None, None

    try:
        before = input_fingerprint(src)
        cached = cached_analysis_for(src, analysis_cache, current_fingerprint=before)
        a = dict(cached if cached else analyze(src, tools))
        if input_fingerprint(src) != before:
            raise ToolError("The input file changed during analysis. Analyze it again.")
        a["_fingerprint"] = before
    except (OSError, ToolError) as exc:
        row["status"] = "FAILED"
        error = (_filesystem_tool_error("Could not analyze the input file", exc, access="input")
                 if isinstance(exc, OSError) else exc)
        row["warnings"] = str(error)
        return row, None, None, None
    if not a["ok"]:
        row["status"] = "FAILED"
        row["warnings"] = a["error"]
        return row, None, None, None

    row["original_lufs"] = "%.2f" % a["integrated_lufs"]
    row["original_tp"] = "%.2f" % a["true_peak_dbtp"]

    try:
        plan = choose_gain(a["integrated_lufs"], a["true_peak_dbtp"], target_lufs)
    except (TypeError, ValueError) as exc:
        row["status"] = "FAILED"
        row["warnings"] = "Invalid audio measurement: " + str(exc)
        return row, None, None, None
    row["ideal_gain_db"] = "%+.2f" % plan.ideal_gain_db
    row["peak_limited_max_gain_db"] = "%+.2f" % plan.peak_limited_max_db
    row["actual_mp3_gain_db"] = "%+.2f" % (plan.steps * STEP_DB)
    warn = list(plan.warnings)
    return row, a, plan, warn


def process_file(src, dst, tools, analysis_cache=None, target_lufs=TARGET_LUFS):
    """Normalize a single file. Returns a report row dict."""
    row, a, plan, warn = _validate_and_plan(src, dst, tools, analysis_cache=analysis_cache,
                                          target_lufs=target_lufs)
    # Apply rows name only verified, published outputs. Failures and no-copy
    # apply rows have no destination. Preview rows retain their proposed path.
    row["output_path"] = ""
    row["actual_mp3_gain_db"] = ""
    if a is None:
        return row

    if plan.steps == 0:
        # Idempotent: do not rewrite the file unnecessarily.
        row["actual_mp3_gain_db"] = "+0.00"
        row["status"] = resolve_status(plan, phase="apply", apply_ok=True, verify_ok=True)
        row["reason"] = plan.reason
        row["warnings"] = "; ".join(warn)
        return row

    candidate = None
    try:
        _check_cancelled()
        try:
            os.makedirs(os.path.dirname(dst) or ".", exist_ok=True)
        except OSError as exc:
            raise _filesystem_tool_error("Could not create the output folder", exc, access="output") from exc
        try:
            fd, candidate = tempfile.mkstemp(suffix=".lufspot_verify_tmp", dir=os.path.dirname(dst) or ".")
        except OSError as exc:
            raise _filesystem_tool_error("Could not create a temporary file", exc, access="output") from exc
        os.close(fd)
        _register_tmp(candidate)
        apply_lossless_gain(src, candidate, plan.steps, tools)
        ok, checks = verify(
            src, candidate,
            {"steps": plan.steps, "orig_lufs": a["integrated_lufs"], "orig_tp": a["true_peak_dbtp"]},
            tools, original_probe=a.get("probe_info"),
        )
        if not ok:
            failed = [key for key, value in checks.items() if value is False]
            readable_names = {
                "codec_mp3": "audio format", "sample_rate_same": "sample rate",
                "bitrate_same": "bitrate", "frame_count_same": "frame count",
                "reanalyze_ok": "loudness measurement", "gain_matches": "gain change",
                "true_peak_safe": "true peak", "metadata_ok": "metadata",
                "no_reencode": "decoded audio",
            }
            raise ToolError("Output verification failed: "
                            + ", ".join(readable_names.get(key, key) for key in failed)
                            + ". No copy was saved.")
        if input_fingerprint(src) != a["_fingerprint"]:
            raise ToolError("The input file changed during normalization. No copy was saved. Analyze it again.")
        try:
            published = _publish_candidate(candidate, dst)
        except OSError as exc:
            raise _filesystem_tool_error("Could not save the verified output", exc, access="output") from exc
        row["output_path"] = published
        row["actual_mp3_gain_db"] = "%+.2f" % (plan.steps * STEP_DB)
        for key in ("resulting_lufs", "resulting_tp"):
            row[key] = "%.2f" % checks[key] if checks.get(key) is not None else ""
        row["status"] = resolve_status(plan, phase="apply")
        row["reason"] = plan.applied_reason or plan.reason
    except Exception as exc:  # A single failed file must not abort its batch.
        row["status"] = "FAILED"
        error = (_filesystem_tool_error(
            "Could not process the file", exc, access="input" if exc.filename == src else "unknown"
        ) if isinstance(exc, OSError) else exc)
        warn.append(str(error))
    finally:
        if candidate is not None:
            try:
                os.unlink(candidate)
            except FileNotFoundError:
                _unregister_tmp(candidate)
            except OSError as exc:
                warn.append("Could not remove a temporary output file: " + str(exc))
            else:
                _unregister_tmp(candidate)
    row["warnings"] = "; ".join(warn)
    return row


def _publish_exclusive(candidate, destination):
    if sys.platform == "darwin":
        # Darwin renamex_np(RENAME_EXCL) also supports volumes without hard links.
        rename = ctypes.CDLL(None, use_errno=True).renamex_np
        rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
        rename.restype = ctypes.c_int
        if rename(os.fsencode(candidate), os.fsencode(destination), 0x00000004):
            code = ctypes.get_errno()
            raise OSError(code, os.strerror(code), destination)
    else:
        os.link(candidate, destination)


def _publish_candidate(candidate, destination):
    """Atomically create a public name without ever replacing an existing file.

    The candidate is on the destination volume. Exclusive publication resolves
    case/Unicode aliases and races in the filesystem; no check-then-replace window.
    """
    base, ext = os.path.splitext(destination)
    for index in itertools.count(1):
        _check_cancelled()
        path = destination if index == 1 else f"{base} ({index}){ext}"
        try:
            _publish_exclusive(candidate, path)
        except FileExistsError:
            continue
        return path


PREVIEW_COLUMNS = [
    "input_path", "output_path", "target_lufs", "original_lufs", "original_tp",
    "ideal_gain_db", "peak_limited_max_gain_db", "actual_mp3_gain_db",
    "status", "reason", "warnings",
]


def preview_file(src, dst, tools, analysis_cache=None, target_lufs=TARGET_LUFS):
    """Analyze a single file and return a plan without applying changes.

    Returns a report-row-style dict with analysis results and the planned
    gain step, but never modifies any file.
    """
    row, a, plan, warn = _validate_and_plan(src, dst, tools, analysis_cache=analysis_cache,
                                          target_lufs=target_lufs)
    if a is None:
        return row

    row["status"] = resolve_status(plan, phase="preview")
    row["reason"] = plan.reason
    row["warnings"] = "; ".join(warn)
    row["_analysis_cache_entry"] = make_analysis_cache_entry(src, a)
    return row


def _unique_path(dst, used):
    if dst not in used and not os.path.exists(dst):
        used.add(dst)
        return dst
    base, ext = os.path.splitext(dst)
    i = 2
    while True:
        cand = "%s (%d)%s" % (base, i, ext)
        if cand not in used and not os.path.exists(cand):
            used.add(cand)
            return cand
        i += 1


def _collect_items(paths, output_root_override=None):
    """Walk *paths* and return (items, output_root).

    *items* is a list of ``(filepath, content_root)`` tuples for every
    discovered file (MP3 or otherwise).  *output_root* is the computed
    destination directory.
    """
    items = []
    roots = []
    for p in paths:
        _check_cancelled()
        p = os.path.abspath(p)
        if os.path.isdir(p):
            roots.append(p)
        elif os.path.isfile(p):
            roots.append(os.path.dirname(p))
        else:
            roots.append(os.path.dirname(p) or p)

    try:
        base = os.path.commonpath(roots) if len(roots) > 1 else roots[0] if roots else os.getcwd()
    except ValueError:
        base = roots[0] if roots else os.getcwd()

    if output_root_override:
        output_root = os.path.join(output_root_override, OUTPUT_FOLDER_NAME)
    elif len(paths) == 1 and os.path.isdir(os.path.abspath(paths[0])):
        output_root = os.path.join(
            os.path.dirname(os.path.abspath(paths[0])), OUTPUT_FOLDER_NAME)
    else:
        output_root = os.path.join(base, OUTPUT_FOLDER_NAME)

    # Existing output trees remain excluded after the output-folder rename.
    output_reals = {
        os.path.realpath(output_root),
        os.path.realpath(os.path.join(os.path.dirname(output_root), "Normalized Audio")),
    }

    def identity(path):
        try:
            stat = os.stat(path)
            return (stat.st_dev, stat.st_ino)
        except OSError:
            return None

    output_identities = {value for path in output_reals if (value := identity(path)) is not None}

    def inside_output(path):
        _check_cancelled()
        canonical = os.path.realpath(path)
        if any(canonical == path or canonical.startswith(path + os.sep) for path in output_reals):
            return True
        if not output_identities:
            return False
        current = canonical
        while True:
            if identity(current) in output_identities:
                return True
            parent = os.path.dirname(current)
            if parent == current:
                return False
            current = parent

    seen_identities: set[tuple[int, int]] = set()
    seen_fallback_paths: set[str] = set()

    def already_seen(path):
        file_identity = identity(path)
        if file_identity is not None:
            if file_identity in seen_identities:
                return True
            seen_identities.add(file_identity)
            return False
        canonical = os.path.realpath(path)
        if canonical in seen_fallback_paths:
            return True
        seen_fallback_paths.add(canonical)
        return False

    for original in paths:
        _check_cancelled()
        p = os.path.abspath(original)
        if os.path.isdir(p):
            cr = p
            for root, dirs, names in os.walk(p, followlinks=False):
                _check_cancelled()
                dirs[:] = sorted(
                    d for d in dirs
                    if not inside_output(os.path.join(root, d))
                )
                for name in sorted(names):
                    _check_cancelled()
                    if name.endswith((".lufspot_tmp", ".lufspot_verify_tmp")):
                        continue
                    fp = os.path.join(root, name)
                    if inside_output(fp) or already_seen(fp):
                        continue
                    items.append((fp, cr))
        else:
            cr = os.path.dirname(p)
            if not inside_output(p) and not already_seen(p):
                items.append((p, cr))

    return items, output_root


def _run_batch(destinations, tools, worker_fn, max_workers, on_progress,
               analysis_cache=None, on_result=None, target_lufs=TARGET_LUFS):
    """Run *worker_fn* over *destinations* with optional parallelism.

    *destinations* is a list of ``(src, dst)`` tuples.  Returns a list of
    report-row dicts in the same order.

    If *on_result* is provided it is invoked as
    ``on_result(row, current, total)`` once per file after the worker
    returns (or fails), carrying the completed row.  This lets callers
    stream per-file results live instead of waiting for the whole batch
    to finish — so a cancelled run still preserves whatever was done.
    """
    target_lufs = validate_target_lufs(target_lufs)
    total = len(destinations)
    if total == 0:
        return []

    if max_workers is None:
        cpu_count = os.cpu_count() or 2
        max_workers = min(max(1, (cpu_count + 1) // 2), total, 4)

    _done = [0]
    _lock = threading.Lock()

    def _run_one(item):
        fp, dst = item
        _check_cancelled()
        try:
            row = worker_fn(fp, dst, tools, analysis_cache=analysis_cache, target_lufs=target_lufs)
        except Exception as exc:  # noqa: BLE001
            row = _failed_row(fp, "Could not process the file: " + str(exc), target_lufs)
        if on_progress or on_result:
            with _lock:
                _done[0] += 1
                cur = _done[0]
                if on_progress:
                    try:
                        on_progress(cur, total, fp, "processing")
                    except Exception:  # Progress observers cannot change a file's outcome.
                        pass
                if on_result:
                    try:
                        on_result(row, cur, total)
                    except Exception:  # noqa: BLE001
                        pass
        return row

    if max_workers <= 1 or total <= 1:
        return [_run_one(item) for item in destinations]

    rows = [None] * total
    with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as pool:
        pending: dict[concurrent.futures.Future, int] = {}
        next_index = 0
        while next_index < total or pending:
            _check_cancelled()
            while next_index < total and len(pending) < max_workers:
                _check_cancelled()
                pending[pool.submit(_run_one, destinations[next_index])] = next_index
                next_index += 1
            done, _ = concurrent.futures.wait(
                pending, timeout=0.1, return_when=concurrent.futures.FIRST_COMPLETED,
            )
            for future in done:
                idx = pending.pop(future)
                try:
                    rows[idx] = future.result()
                except Exception as exc:
                    fp, dst = destinations[idx]
                    rows[idx] = _failed_row(fp, "Could not process the file: " + str(exc), target_lufs)

    return rows


def _build_destinations(paths, output_root=None, content_roots=None):
    """Collect items from *paths* and return (destinations, output_root).

    *destinations* is a list of ``(src, dst)`` tuples with unique output
    paths.
    """
    if content_roots is not None:
        content_roots = {os.path.abspath(path): root for path, root in content_roots.items()}
    items, computed_output_root = _collect_items(paths, output_root)
    output_root = computed_output_root
    destinations = []
    used: set[str] = set()
    for fp, cr in items:
        _check_cancelled()
        if content_roots is not None:
            if fp not in content_roots:
                raise ToolError("The request is missing a content root for a selected file.")
            cr = content_roots[fp]
            if os.path.commonpath([os.path.realpath(fp), os.path.realpath(cr)]) != os.path.realpath(cr):
                raise ToolError("A selected file is outside its source folder.")
        rel = os.path.relpath(os.path.realpath(fp), os.path.realpath(cr)) if content_roots is not None else os.path.relpath(fp, cr)
        dst = os.path.join(output_root, rel)
        if os.path.commonpath([os.path.realpath(dst), os.path.realpath(output_root)]) != os.path.realpath(output_root):
            raise ToolError("The destination is outside the output folder.")
        dst = _unique_path(dst, used)
        destinations.append((fp, dst))
    return destinations, output_root


def preview_paths(paths, tools, max_workers=None, on_progress=None,
                   on_result=None, analysis_cache=None, output_root=None, content_roots=None,
                   target_lufs=TARGET_LUFS):
    """Analyze a list of dropped files/folders without applying changes.

    Returns (preview_rows, output_root) -- same layout as process_paths()
    but only runs analysis and gain selection (no file modification).

    *analysis_cache* maps canonical input paths to fingerprinted entries
    from a prior preview. Matching stat and SHA-256 checks are required
    before reusing source measurements.

    If *output_root* is provided, it overrides the auto-computed output
    directory.
    """
    target_lufs = validate_target_lufs(target_lufs)
    destinations, output_root = _build_destinations(paths, output_root, content_roots)
    rows = _run_batch(destinations, tools, preview_file, max_workers,
                      on_progress, analysis_cache=analysis_cache,
                      on_result=on_result, target_lufs=target_lufs)
    return rows, output_root


def process_paths(paths, tools, max_workers=None, on_progress=None,
                   analysis_cache=None, on_result=None, output_root=None, content_roots=None,
                   target_lufs=TARGET_LUFS):
    """Process a list of dropped files/folders.

    Returns (rows, output_root).

    Output layout:
      * A single dropped *folder* "Library" is mirrored under a sibling
        `LUFSpot Normalized Audio/` directory, i.e. Library/Artist/Album/Track.mp3
        -> LUFSpot Normalized Audio/Artist/Album/Track.mp3
      * Dropped files (or multiple items) are mirrored under
        <common parent>/LUFSpot Normalized Audio/, preserving relative layout.

    *analysis_cache* maps canonical input paths to fingerprinted entries
    from a prior preview. Matching stat and SHA-256 checks are required
    before reusing source measurements.

    If *output_root* is provided, it overrides the auto-computed output
    directory.
    """
    target_lufs = validate_target_lufs(target_lufs)
    destinations, output_root = _build_destinations(paths, output_root, content_roots)
    rows = _run_batch(destinations, tools, process_file, max_workers,
                      on_progress, analysis_cache=analysis_cache,
                      on_result=on_result, target_lufs=target_lufs)
    return rows, output_root


# ---------------------------------------------------------------------------
# Reporting helpers
# ---------------------------------------------------------------------------

REPORT_COLUMNS = [
    "input_path", "output_path", "target_lufs", "original_lufs", "original_tp",
    "ideal_gain_db", "peak_limited_max_gain_db", "actual_mp3_gain_db",
    "resulting_lufs", "resulting_tp", "status", "reason", "warnings",
]


def write_csv(report_path, rows):
    """Publish a complete, synced report without replacing an existing file."""
    temporary = None
    try:
        directory = os.path.dirname(report_path) or "."
        os.makedirs(directory, exist_ok=True)
        fd, temporary = tempfile.mkstemp(suffix=".lufspot_tmp", dir=directory)
        _register_tmp(temporary)
        with os.fdopen(fd, "w", newline="", encoding="utf-8") as f:
            w = csv.DictWriter(f, fieldnames=REPORT_COLUMNS)
            w.writeheader()
            for row in rows:
                w.writerow({key: row.get(key, "") for key in REPORT_COLUMNS})
            f.flush()
            os.fsync(f.fileno())
        _check_cancelled()
        _publish_exclusive(temporary, report_path)
    except FileExistsError as exc:
        raise ToolError("Report already exists; choose a different report path") from exc
    except OSError as exc:
        raise _filesystem_tool_error("Could not save the report", exc, access="output") from exc
    finally:
        if temporary is not None:
            try:
                os.unlink(temporary)
            except FileNotFoundError:
                _unregister_tmp(temporary)
            except OSError:
                pass
            else:
                _unregister_tmp(temporary)


def summarize(rows: list[dict[str, str]]) -> tuple[dict[str, int], str]:
    """Return a (counts_dict, human_summary_string) tuple."""
    counts: dict[str, int] = {}
    for r in rows:
        counts[r["status"]] = counts.get(r["status"], 0) + 1
    total = len(rows)

    # Preview phase groupings
    ready = counts.get("READY", 0) + counts.get("CAP_READY", 0)
    capped_ready = counts.get("CAP_NORMAL", 0)
    already_normal = counts.get("NORMAL", 0)

    # Apply phase groupings
    normalized = counts.get("NORMALIZED", 0) + counts.get("CAP_NORMALIZED", 0)
    already_cap_normal = counts.get("ALREADY_CAP_NORMAL", 0)
    already_normal_applied = counts.get("ALREADY_NORMAL", 0)

    skipped = counts.get("SKIPPED_NOT_MP3", 0) + counts.get("SKIPPED_NOT_FOUND", 0)
    failed = counts.get("FAILED", 0)

    # Warnings: files with warnings in success/ready states
    warning_statuses = (
        "READY", "CAP_READY", "CAP_NORMAL", "NORMAL",
        "NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL", "ALREADY_NORMAL",
    )
    warnings = sum(1 for r in rows if r["warnings"] and r["status"] in warning_statuses)
    counts["warnings"] = warnings

    # Build human-readable parts based on which phase statuses are present
    parts = ["%d %s processed" % (total, "file" if total == 1 else "files")]
    if ready:
        parts.append("%d ready" % ready)
    if capped_ready:
        parts.append("%d unable to boost" % capped_ready)
    if already_normal:
        parts.append("%d unchanged (near target)" % already_normal)
    if normalized:
        parts.append("%d normalized" % normalized)
    if already_cap_normal:
        parts.append("%d unable to boost" % already_cap_normal)
    if already_normal_applied:
        parts.append("%d unchanged (near target)" % already_normal_applied)
    if skipped:
        parts.append("%d skipped" % skipped)
    if warnings:
        parts.append("%d %s with warnings" % (warnings, "file" if warnings == 1 else "files"))
    if failed:
        parts.append("%d failed" % failed)

    return counts, " — ".join(parts)
