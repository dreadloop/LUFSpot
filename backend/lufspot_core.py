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
  * An input file is replaced only with a fully verified candidate, in one atomic
    rename, and only if the input is unchanged since analysis. There is no backup,
    so a candidate must also prove that its undo tag restores the input's audio.

Performance notes:
  * File analysis and processing use concurrent.futures.ThreadPoolExecutor
    for parallelism. Audio tools run outside the GIL, and the decoded sample
    comparison releases it inside Accelerate. Worker count is bounded to limit
    resource contention.
  * _probe_all() consolidates format and metadata probes. Frame counts require
    separate probes during verification.
  * The re-encode check decodes full files at native sample rate using chunked
    streaming (64K-sample chunks) to compare every sample against the expected
    gain factor, with bounded memory.
"""

from __future__ import annotations

import atexit
import concurrent.futures
import contextlib
import ctypes
import errno
import fcntl
import hashlib
import itertools
import json
import math
import os
import re
import selectors
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass
from typing import Any, Literal

_MODULE_DIR = os.path.dirname(os.path.abspath(__file__))
_VENDOR_DIR = os.path.join(_MODULE_DIR, "vendor")
if os.path.isdir(_VENDOR_DIR):
    sys.path.insert(0, _VENDOR_DIR)

try:
    from mutagen import MutagenError
    from mutagen._util import delete_bytes, resize_bytes
    from mutagen.apev2 import TEXT, APENoHeaderError, APEv2, _APEv2Data
    from mutagen.id3 import ID3, Frames, ID3NoHeaderError
    from mutagen.id3._tags import ID3Header, determine_bpi
    from mutagen.id3._util import BitPaddedInt, unsynch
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
WORK_SUFFIX = ".lufspot_tmp"  # Temporary folders, never collected as input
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
# Decoder rounding grows with the level, so REENCODE_ABS_TOL refuses correct changes
# to loud tracks and large boosts. This limit also accepts some re-encoded audio. Use
# it only where _require_reversible() must also pass, which rules out a re-encode.
REVERSIBLE_ABS_TOL = 1e-5
REENCODE_CHUNK_SAMPLES = 65536

# ebur128 discards blocks below -70 LUFS and reports exactly -70 when none
# remain. It counts blocks above +10 LUFS as +10. Neither limit is a measurement.
EBUR128_MIN_LUFS = -70.0
EBUR128_MAX_LUFS = 10.0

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
    "mp3gain_album_minmax",
    "lufspot_replaygain",
    "replaygain_track_gain",
    "replaygain_track_peak",
    "replaygain_album_gain",
    "replaygain_album_peak",
}

# These describe the audio level, so they must follow a gain change. The
# reference loudness does not depend on the audio and must stay the same.
REPLAYGAIN_TAGS = {
    "replaygain_track_gain",
    "replaygain_track_peak",
    "replaygain_album_gain",
    "replaygain_album_peak",
}

# What mp3rgain records about its own changes.
GAIN_HISTORY_TAGS = ("mp3gain_undo", "mp3gain_minmax", "mp3gain_album_minmax")

# An APE tag with the total steps by which LUFSpot has changed the ReplayGain
# values in ID3. Other gain tools, and LUFSpot before this tag, can record undo steps
# without changing those values, so undo steps alone cannot tell how to restore them.
REPLAYGAIN_RECORD_TAG = "LUFSPOT_REPLAYGAIN"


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
        applied_reason: Past-tense reason for a normalized file, when it differs.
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
        message = "Disk full. Free some space, then try again."
    elif exc.errno == errno.ENAMETOOLONG:
        message = "File path too long. Shorten the file or folder names."
    elif exc.errno in (errno.EACCES, errno.EPERM):
        if access == "input":
            message = "Cannot read the input file. Check its permissions."
        elif access == "folder":
            message = "Cannot write to the file's folder. Check its permissions."
        else:
            message = "Permission denied. Check the file and folder permissions."
    elif exc.errno == errno.EROFS:
        message = "The drive is read-only."
    else:
        message = f"{action}: {exc}"
    if exc.errno in (errno.ENOSPC, errno.ENAMETOOLONG, errno.EACCES, errno.EPERM, errno.EROFS):
        message = f"{action}: {message}"
    return ToolError(message)


def _load_vdsp():
    """Load the Accelerate functions that compare decoded audio.

    Accelerate is part of macOS. If it cannot load, tool discovery reports an
    error, because no output could be verified.
    """
    pointer, stride, count = ctypes.c_void_p, ctypes.c_long, ctypes.c_ulong
    scalar = ctypes.POINTER(ctypes.c_double)
    signatures = {
        "vDSP_vspdp": (pointer, stride, pointer, stride, count),
        "vDSP_vsmulD": (pointer, stride, scalar, pointer, stride, count),
        "vDSP_vsaddD": (pointer, stride, scalar, pointer, stride, count),
        "vDSP_vsubD": (pointer, stride, pointer, stride, pointer, stride, count),
        "vDSP_vabsD": (pointer, stride, pointer, stride, count),
        "vDSP_svemgD": (pointer, stride, scalar, count),
        "vDSP_maxvD": (pointer, stride, scalar, count),
    }
    try:
        library = ctypes.CDLL("/System/Library/Frameworks/Accelerate.framework/Accelerate")
        for name, argtypes in signatures.items():
            function = getattr(library, name)
            function.argtypes = argtypes
            function.restype = None
    except (OSError, AttributeError):
        return None
    return library


_VDSP = _load_vdsp()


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
    if _VDSP is None:
        raise ToolError(
            "Audio verification is unavailable because the macOS Accelerate framework "
            "did not load. Restart your Mac, then try again."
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


def _run(tools, cmd, timeout=SHORT_TOOL_TIMEOUT_SECONDS, operation="tool", *,
         stdout_tail=None, **kw):
    """Run a tool. With *stdout_tail*, keep only that many final stdout bytes."""
    proc = _start_process(cmd, env=tools["env"], stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, **kw)
    deadline = time.monotonic() + timeout
    reader = None
    tail = bytearray()

    def keep_tail(pipe):
        with pipe:
            while data := pipe.read1(65536):
                tail.extend(data)
                del tail[:-stdout_tail]

    try:
        if stdout_tail is not None:
            reader = threading.Thread(target=keep_tail, args=(proc.stdout,), daemon=True)
            reader.start()
            proc.stdout = None  # The reader owns the pipe, so communicate() must not.
        while True:
            _check_cancelled()
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise ToolError(f"{operation} timed out after {timeout} seconds")
            try:
                stdout, stderr = proc.communicate(timeout=min(0.1, remaining))
                _check_cancelled()
                if reader is not None:
                    reader.join(timeout=1)
                    if reader.is_alive():
                        raise ToolError(f"{operation} did not finish its output")
                    stdout = bytes(tail)
                return subprocess.CompletedProcess(cmd, proc.returncode, stdout, stderr)
            except subprocess.TimeoutExpired:
                continue
    finally:
        _stop_process(proc)
        if reader is not None:
            reader.join(timeout=1)


# ffmpeg tags messages with a component and memory address, such as
# "[mp3 @ 0x6000012c8000]", and repeats full paths. Reasons appear in the app, so
# keep the message and show only file names.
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
    """Integrated loudness (LUFS) via ffmpeg's BS.1770 ebur128 filter.

    The filter's summary rounds to 0.1 LU, so read the running value it attaches
    to every 100 ms of audio. The last one covers the whole file.

    BS.1770 defines its weighting filter at 48 kHz. Resample to that rate, because
    the filter's own adaptation reads up to 0.25 LU high at low sample rates.
    """
    cmd = [
        tools["ffmpeg"], "-hide_banner", "-nostats", "-i", path,
        "-af", "aresample=48000,ebur128=metadata=1:framelog=quiet,"
               "ametadata=mode=print:key=lavfi.r128.I:file=-",
        "-f", "null", "-",
    ]
    # A long file prints megabytes of running values. Only the last one matters.
    proc = _run(
        tools, cmd, timeout=_duration_timeout(duration),
        operation="Loudness analysis", stdout_tail=4096,
    )
    if proc.returncode != 0:
        snippet = _tool_diagnostic(proc.stderr, cmd)
        raise ToolError(
            "Loudness analysis failed (exit code %d): %s" % (proc.returncode, snippet)
        )
    unmeasurable = "Loudness could not be measured. The file may be silent."
    if not proc.stdout:
        # Audio shorter than one 100 ms step produces no values.
        raise ToolError(unmeasurable)
    m = re.search(rb"(?:^|\n)lavfi\.r128\.I=(-?\d+\.\d+|-?inf|-?nan)\n\Z", proc.stdout)
    if not m:
        raise ToolError("Loudness analysis returned no measurement.")
    measured = float(m.group(1))
    if not math.isfinite(measured) or measured <= EBUR128_MIN_LUFS:
        raise ToolError(unmeasurable)
    if measured >= EBUR128_MAX_LUFS:
        raise ToolError("Loudness could not be measured. The audio is too loud.")
    return measured


def measure_true_peak(path, tools, mult=4, sr=None, duration=None):
    """Independent true-peak estimate: oversample then measure peak.

    This is intentionally a *different* ffmpeg code path from the ebur128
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
    before = os.stat(canonical)
    digest = _sha256(canonical)
    after = os.stat(canonical)
    if (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (
        after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns
    ) or os.path.realpath(path) != canonical:
        raise ToolError("The input file changed while it was being checked. Analyze it again.")
    return {
        "canonical_path": canonical,
        "size": before.st_size,
        "mtime_ns": before.st_mtime_ns,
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
        info = os.stat(canonical)
        if (fingerprint.get("canonical_path") != canonical
                or fingerprint.get("size") != info.st_size
                or fingerprint.get("mtime_ns") != info.st_mtime_ns):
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
                shutil.rmtree(path)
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


@contextlib.contextmanager
def _work_folder(real, warnings):
    """Yield a private folder beside *real*, on the same volume for the final rename.

    The gain tool also writes its own temporary files beside the file it edits, so
    everything stays in one owned folder that cancellation can remove whole.
    """
    try:
        folder = tempfile.mkdtemp(prefix=".", suffix=WORK_SUFFIX, dir=os.path.dirname(real))
    except OSError as exc:
        raise _filesystem_tool_error("Could not create a temporary folder", exc, access="folder") from exc
    _register_tmp(folder)
    try:
        yield folder
    finally:
        try:
            shutil.rmtree(folder)
        except FileNotFoundError:
            _unregister_tmp(folder)
        except OSError as exc:
            # Keep ownership so the final cleanup tries again.
            warnings.append("Could not remove a temporary folder: " + str(exc))
        else:
            _unregister_tmp(folder)


def _copy_input(src, dst):
    """Copy bytes in bounded chunks so cancellation can interrupt large inputs."""
    with open(src, "rb") as source, open(dst, "wb") as target:
        while True:
            _check_cancelled()
            chunk = source.read(1024 * 1024)
            if not chunk:
                break
            target.write(chunk)


def _run_gain_tool(src, dst, arguments, tools):
    _check_cancelled()
    try:
        _copy_input(src, dst)
    except OSError as exc:
        raise _filesystem_tool_error(
            "Could not copy the file", exc,
            access="input" if exc.filename == src else "folder" if exc.filename == dst else "unknown",
        ) from exc
    cmd = [tools["mp3rgain"], *arguments, dst]
    proc = _run(tools, cmd, operation="Gain adjustment")
    if proc.returncode != 0:
        raise ToolError("mp3rgain failed: " + _tool_diagnostic(proc.stderr, cmd))
    if not os.path.exists(dst):
        raise ToolError("mp3rgain produced no output")
    _check_cancelled()


def apply_lossless_gain(src, dst, steps, tools):
    """Write a gain-adjusted copy of *src* to the caller-owned path *dst*."""
    _run_gain_tool(src, dst, ["-g", str(int(steps))], tools)
    if MUTAGEN_AVAILABLE:
        adjust_replaygain_tags(src, dst, steps)


def undo_lossless_gain(src, dst, tools):
    """Write a copy of *src* with its recorded gain changes undone to *dst*.

    `mp3rgain -u` would also delete the ReplayGain tags. Apply the recorded steps
    instead, change those tags back, and then remove the gain history.
    """
    undo = read_undo_steps(src)
    if undo is None or undo[0] != undo[1]:
        raise ToolError("The file has no usable undo information.")
    _run_gain_tool(src, dst, ["-g", str(undo[0])], tools)
    adjust_replaygain_tags(src, dst, undo[0], id3_steps=_id3_undo_steps(src, undo[0]))
    _edit_ape_items(dst, dict.fromkeys((*GAIN_HISTORY_TAGS, REPLAYGAIN_RECORD_TAG.lower())))


def read_undo_steps(path):
    """Return the (left, right) steps that undo recorded gain changes, or None."""
    try:
        value = APEv2(path).get("MP3GAIN_UNDO")
    except APENoHeaderError:
        return None
    except MutagenError as exc:
        raise ToolError("The file's undo information is damaged.") from exc
    if value is None:
        return None
    match = re.fullmatch(r"\s*([+-]?\d{1,4})\s*,\s*([+-]?\d{1,4})\s*,\s*[NW]\s*", str(value), re.IGNORECASE)
    if match is None:
        raise ToolError("The file's undo information is damaged.")
    return int(match[1]), int(match[2])


def read_replaygain_record(path):
    """Return the steps by which LUFSpot has changed ReplayGain values in ID3."""
    try:
        value = APEv2(path).get(REPLAYGAIN_RECORD_TAG)
    except APENoHeaderError:
        return 0
    if value is None:
        return 0
    if not re.fullmatch(r"[+-]?\d{1,4}", str(value)):
        raise ToolError("The file's undo information is damaged.")
    return int(str(value))


def _id3_undo_steps(path, undo_steps):
    """Return the steps that undo earlier changes to ReplayGain values in ID3.

    Gain tools that adjust ReplayGain do so in APE, so values there follow every
    recorded change. In ID3 only mp3rgain 3.20 does, for some text layouts, and it
    leaves gains with six decimals. Without that sign, undo only LUFSpot's changes.
    """
    for (container, name, _), texts in _read_replaygain(path).items():
        if container == "ID3" and name.lower().endswith("_gain"):
            if any(re.search(r"\.[0-9]{6}(?![0-9])", text) for text in texts):
                return undo_steps
    return -read_replaygain_record(path)


def can_restore(path):
    """Whether *path* records a gain change that restore_file() can undo."""
    try:
        undo = read_undo_steps(path)
    except (OSError, ToolError):
        return False
    return undo is not None and undo[0] == undo[1] != 0


def _require_reversible(real, candidate, steps, folder, tools, duration=None):
    """Refuse a candidate unless undoing it brings back the input's audio.

    A valid tag is not enough. mp3rgain clamps the MP3 gain field at its limits,
    and undoing a clamped change reports success without restoring the audio.
    """
    try:
        before = read_undo_steps(real) or (0, 0)
    except ToolError:
        before = (0, 0)  # mp3rgain starts a new history over a damaged tag.
    if before[0] != before[1]:
        raise ToolError("An earlier gain change treated the left and right channels differently, "
                        "so LUFSpot could not restore this file later. The file was not changed.")
    expected = before[0] - steps
    if read_undo_steps(candidate) != (expected, expected):
        raise ToolError("The gain change has no usable undo information. The file was not changed.")

    undone = os.path.join(folder, "undone.mp3")
    undo_lossless_gain(candidate, undone, tools)
    reference = real
    if before[0]:
        # Undo also reverses gain changes made before this one.
        reference = os.path.join(folder, "reference.mp3")
        undo_lossless_gain(real, reference, tools)
    # The bytes can differ while the audio matches, for example where silent
    # frames sit at the gain field's lower limit. Re-encoded audio matches neither.
    if _sha256(undone) != _sha256(reference) and not _decodes_identically(reference, undone, tools, duration):
        raise ToolError("This gain change could not be undone later. The file was not changed.")


# ---------------------------------------------------------------------------
# In-place replacement
# ---------------------------------------------------------------------------

class _AttrList(ctypes.Structure):
    _fields_ = [("bitmapcount", ctypes.c_ushort), ("reserved", ctypes.c_uint16),
                ("commonattr", ctypes.c_uint32), ("volattr", ctypes.c_uint32),
                ("dirattr", ctypes.c_uint32), ("fileattr", ctypes.c_uint32),
                ("forkattr", ctypes.c_uint32)]


def _copy_attributes(src, dst):
    """Give *dst* all of *src*'s attributes except its modified date, which is now."""
    source = os.stat(src)
    target = os.stat(dst)
    if (source.st_uid, source.st_gid) != (target.st_uid, target.st_gid):
        os.chown(dst, source.st_uid, source.st_gid)
    if sys.platform != "darwin":
        shutil.copystat(src, dst)
        os.utime(dst)
        return

    libc = ctypes.CDLL(None, use_errno=True)

    def require(succeeded):
        if not succeeded:
            code = ctypes.get_errno()
            raise OSError(code, os.strerror(code), dst)

    source_path, target_path = os.fsencode(src), os.fsencode(dst)
    # copyfile() leaves an ACL inherited from the folder in place when the source
    # has none, so clear it first.
    libc.acl_init.restype = ctypes.c_void_p
    libc.acl_set_file.argtypes = [ctypes.c_char_p, ctypes.c_int, ctypes.c_void_p]
    libc.acl_free.argtypes = [ctypes.c_void_p]
    acl = libc.acl_init(0)
    require(acl)
    try:
        cleared = libc.acl_set_file(target_path, 0x100, acl) == 0  # ACL_TYPE_EXTENDED
        # Volumes without ACL support have nothing to clear.
        require(cleared or ctypes.get_errno() in (errno.ENOTSUP, errno.EOPNOTSUPP))
    finally:
        libc.acl_free(acl)

    libc.copyfile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_uint32]
    # COPYFILE_ACL | COPYFILE_STAT | COPYFILE_XATTR
    require(libc.copyfile(source_path, target_path, None, 0x7) == 0)
    os.utime(dst)

    # copyfile() does not keep the creation date.
    attributes = _AttrList(bitmapcount=5, commonattr=0x200)  # ATTR_CMN_CRTIME
    for function in (libc.getattrlist, libc.setattrlist):
        function.argtypes = [ctypes.c_char_p, ctypes.POINTER(_AttrList), ctypes.c_void_p,
                             ctypes.c_size_t, ctypes.c_uint32]
    created = ctypes.create_string_buffer(20)  # uint32 length, then a timespec
    require(libc.getattrlist(source_path, attributes, created, 20, 0) == 0)
    require(libc.setattrlist(target_path, attributes, ctypes.byref(created, 4), 16, 0) == 0)


def _flush_to_disk(path):
    descriptor = os.open(path, os.O_RDONLY)
    try:
        if hasattr(fcntl, "F_FULLFSYNC"):
            try:
                # fsync() on macOS can leave data in the drive's own cache.
                fcntl.fcntl(descriptor, fcntl.F_FULLFSYNC)
                return
            except OSError:
                pass  # Some network and external volumes support only fsync().
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def _require_replaceable(real):
    """Refuse files that a rename would replace against the user's intent."""
    info = os.stat(real)
    locked = stat.UF_IMMUTABLE | stat.UF_APPEND | stat.SF_IMMUTABLE | stat.SF_APPEND
    if getattr(info, "st_flags", 0) & locked:
        raise ToolError("The file is locked. Unlock it in Finder, then try again.")
    if info.st_nlink > 1:
        raise ToolError("The file has more than one hard link. Replacing it would separate it from the others.")
    # A rename can replace a read-only file when its folder is writable.
    if not os.access(real, os.W_OK):
        raise ToolError("The file is read-only. Change its permissions, then try again.")
    delete_ok = 1 << 12  # _DELETE_OK from <sys/unistd.h>
    if sys.platform == "darwin" and not os.access(real, delete_ok):
        raise ToolError("The file cannot be replaced. Check the permissions of the file and its folder.")


def _require_supported_tags(real):
    """Refuse an APE tag at the start of a file, which mp3rgain hides with a new tag at the end."""
    if not MUTAGEN_AVAILABLE:
        return
    with open(real, "rb") as stream:
        if _APEv2Data(stream).is_at_start:
            raise ToolError("The file's APE tag is at its start, where LUFSpot cannot update it.")


INPUT_CHANGED = "The file changed while LUFSpot was working on it, so it was not replaced. Analyze it again."


def _swap_into_place(candidate, src, fingerprint):
    """Replace the unchanged input with the verified candidate in one rename."""
    real = fingerprint["canonical_path"]

    def identity():
        info = os.stat(real)
        return info.st_dev, info.st_ino, info.st_ctime_ns

    _require_replaceable(real)
    before = identity()
    _copy_attributes(real, candidate)
    _flush_to_disk(candidate)
    # The change time also covers attributes edited after they were copied.
    if input_fingerprint(src) != fingerprint or identity() != before:
        raise ToolError(INPUT_CHANGED)
    _check_cancelled()
    os.replace(candidate, real)


# ---------------------------------------------------------------------------
# ReplayGain tags
# ---------------------------------------------------------------------------


def _parse_replaygain(name, text):
    """Match (space, sign, number, suffix), or return None if unreadable."""
    suffix = r"\s*(?:dB)?\s*" if name.lower().endswith("_gain") else r"\s*"
    match = re.fullmatch(
        r"(\s*)([+-]?)([0-9]{1,6}(?:\.[0-9]*)?|\.[0-9]+)(" + suffix + ")", text, re.IGNORECASE)
    if match and match[2] == "-" and name.lower().endswith("_peak"):
        return None
    return match


def _adjust_replaygain_text(name, text, steps):
    """Offset one gain or peak by a signed step count, keeping its style.

    Return unreadable text unchanged. The opposite step count restores the usual
    two-decimal gains and six-decimal peaks exactly.
    """
    match = _parse_replaygain(name, text)
    if match is None or not steps:
        return text
    space, sign, number, suffix = match.groups()
    places = min(len(number.partition(".")[2]), 9)
    if name.lower().endswith("_gain"):
        # One decimal at least, or rounding alone could move playback by 0.5 dB.
        places = max(places, 1)
        value = f"{float(sign + number) - steps * EXACT_STEP_DB:+.{places}f}"
        if float(value) == 0:
            value = "+" + value[1:]
        if not sign:
            value = value.lstrip("+")
        return space + value + suffix
    factor = 2 ** (steps / 4)
    # Lowering a peak can merge neighboring values at the same precision. Use the
    # fewest decimals that still lead back to the current text.
    for digits in range(max(min(places, 6), 2), places + 6):
        value = f"{float(number) * factor:.{digits}f}"
        if f"{float(value) / factor:.{places}f}" == f"{float(number):.{places}f}":
            break
    return space + sign + value + suffix


def _adjust_txxx(data, steps):
    """Adjust a decoded TXXX payload, or return it unchanged."""
    codec = {0: "latin-1", 1: "utf-16-be" if data[1:3] == b"\xfe\xff" else "utf-16-le",
             2: "utf-16-be", 3: "utf-8"}.get(data[0] if data else -1)
    if codec is None:
        return data
    # Some writers end UTF-16 text with a single NUL byte.
    end = len(data) - (len(data) - 1) % 2 if data[0] in (1, 2) else len(data)
    try:
        desc, *values = data[1:end].decode(codec).split("\0")
    except UnicodeDecodeError:
        return data
    mark = "\ufeff" if data[0] == 1 else ""
    name = desc.removeprefix(mark)
    if name.lower() not in REPLAYGAIN_TAGS:
        return data
    for index, value in enumerate(values):
        text = value.removeprefix(mark)
        values[index] = value[:len(value) - len(text)] + _adjust_replaygain_text(name, text, steps)
    return data[:1] + "\0".join([desc, *values]).encode(codec) + data[end:]


def _adjust_id3_frame(frame, header, bpi, steps):
    """Adjust one raw TXXX frame, keeping its flags and unsynchronisation."""
    header_size = 6 if header.version < (2, 3, 0) else 10
    data = frame[header_size:]
    flags = frame[9] if header_size == 10 else 0
    v24 = header.version >= (2, 4, 0)
    if flags & (0x4C if v24 else 0xE0):
        # Compressed, encrypted or grouped. Verification rejects a stale value
        # in a compressed frame. Mutagen cannot read the other two kinds, so
        # they stay unchanged like any unknown frame.
        return frame
    has_length = v24 and flags & 0x01
    if has_length:
        data = data[4:]
    unsynced = v24 and (flags & 0x02 or header.f_unsynch)
    if unsynced:
        try:
            data = unsynch.decode(data)
        except ValueError:  # Some writers set the flag without encoding.
            unsynced = False
    adjusted = _adjust_txxx(data, steps)
    if adjusted == data:
        return frame
    length = BitPaddedInt.to_str(len(adjusted)) if has_length else b""
    data = length + (unsynch.encode(adjusted) if unsynced else adjusted)
    if header_size == 6:
        return frame[:3] + len(data).to_bytes(3, "big") + data
    size = BitPaddedInt.to_str(len(data)) if bpi is BitPaddedInt else len(data).to_bytes(4, "big")
    return frame[:4] + size + frame[8:10] + data


def _read_id3_region(stream):
    """Return the ID3 header, its frame offset, and the tag with trailing zeros.

    mp3rgain counts zero bytes after the tag as padding, so they belong to the
    region it may have rewritten.
    """
    header = ID3Header(stream)
    start = stream.tell()
    stream.seek(0)
    region = stream.read(header.size)
    if len(region) != header.size:
        raise ToolError("The ID3 tag is incomplete.")
    while chunk := stream.read(65536):
        audio = chunk.lstrip(b"\0")
        region += bytes(len(chunk) - len(audio))
        if audio:
            break
    return header, start, region


def _adjust_id3_replaygain(original, candidate, steps):
    """Give *candidate* the source's ID3 tag with adjusted ReplayGain frames.

    Every other tag byte is copied. Mutagen's save would convert the version,
    reorder frames and drop data, and mp3rgain does the same when it can read the
    values. Starting from the source also prevents a second adjustment.
    """
    with open(original, "rb") as stream:
        header, start, region = _read_id3_region(stream)
    body = region[start:header.size]
    old_size = len(body)
    unsynced = header.version < (2, 4, 0) and header.f_unsynch
    if unsynced:
        try:
            body = unsynch.decode(body)
        except ValueError:
            unsynced = False
    name_size, header_size = (3, 6) if header.version < (2, 3, 0) else (4, 10)
    bpi = determine_bpi(body, Frames) if header.version >= (2, 4, 0) else int
    frames = bytearray()
    offset = 0
    while offset + header_size <= len(body):
        name = body[offset:offset + name_size]
        if not name.strip(b"\0"):
            break
        size = bpi(int.from_bytes(body[offset + name_size:offset + 2 * name_size], "big"))
        frame = body[offset:offset + header_size + size]
        offset += header_size + size
        if name.rstrip(b"\0") in (b"TXX", b"TXXX"):
            frame = _adjust_id3_frame(frame, header, bpi, steps)
        frames += frame
    if frames != body[:offset]:
        extended = header._extdata if header.f_extended else b""
        has_crc = (extended[:1] >= b"\x80" if header.version < (2, 4, 0)
                   else len(extended) > 1 and extended[1] & 0x20)
        if has_crc or (header.version >= (2, 4, 0) and header.f_footer):
            raise ToolError("The ReplayGain tags use an unsupported ID3 layout.")
        tail = body[offset:]
        if tail.strip(b"\0"):
            frames += tail
        # Padding absorbs the change, so the audio moves only when it runs out.
        new_body = (unsynch.encode(bytes(frames)) if unsynced else bytes(frames)).ljust(old_size, b"\0")
        region = (region[:6] + BitPaddedInt.to_str(start - 10 + len(new_body)) + region[10:start]
                  + new_body + region[header.size:])
    with open(candidate, "r+b") as stream:
        current = _read_id3_region(stream)[2]
        if current != region:
            resize_bytes(stream, len(current), len(region), 0)
            stream.seek(0)
            stream.write(region)


def _edit_ape_items(path, values, added=()):
    """Replace or, for None, remove existing items in an APEv2 tag at the end of a file.

    *added* holds (name, value) text items to append. Every other byte is kept.
    A tag left without items is removed.
    """
    with open(path, "r+b") as stream:
        ape = _APEv2Data(stream)
        if ape.tag is None or ape.footer is None or ape.is_at_start:
            return
        items = bytearray()
        count = offset = 0
        for _ in range(ape.items):
            size = int.from_bytes(ape.tag[offset:offset + 4], "little")
            value_start = ape.tag.index(b"\0", offset + 8) + 1
            name = ape.tag[offset + 8:value_start - 1].decode("ascii")
            value = values.get(name.lower(), ape.tag[value_start:value_start + size])
            if value is not None:
                items += len(value).to_bytes(4, "little") + ape.tag[offset + 4:value_start] + value
                count += 1
            offset = value_start + size
        for name, value in added:
            items += len(value).to_bytes(4, "little") + bytes(4) + name.encode("ascii") + b"\0" + value
            count += 1
        if not count:
            delete_bytes(stream, ape.end - ape.start, ape.start)
            return
        items += ape.tag[offset:]
        size_field = (len(items) + 32).to_bytes(4, "little") + count.to_bytes(4, "little")
        stream.seek(ape.footer)
        ending = bytearray(stream.read())
        ending[12:20] = size_field
        if ape.header != ape.data:
            stream.seek(ape.header + 12)
            stream.write(size_field)
        stream.seek(ape.data)
        stream.write(items + ending)
        stream.truncate()


def _read_replaygain(path):
    """Return {(container, name, encoding): [text, ...]} for gains and peaks."""
    values = {}
    try:
        for frame in ID3(path).getall("TXXX"):
            if frame.desc.lower() in REPLAYGAIN_TAGS:
                values["ID3", frame.desc, int(frame.encoding)] = list(frame.text)
    except ID3NoHeaderError:
        pass
    try:
        for name, value in APEv2(path).items():
            if name.lower() in REPLAYGAIN_TAGS:
                values["APE", name.lower(), value.kind] = (
                    str(value).split("\0") if value.kind == TEXT else [repr(value)])
    except APENoHeaderError:
        pass
    return values


def adjust_replaygain_tags(original, candidate, steps, id3_steps=None):
    """Make ReplayGain tags follow a gain change, so players keep their level.

    *candidate* must be *original* after `mp3rgain -g steps`, with its tags still
    present (`mp3rgain -u` deletes them). Only existing tags change, and files
    without ReplayGain tags are left alone. Whether mp3rgain adjusts ID3 and
    APE values depends on its version and on how they are stored, so every value
    LUFSpot can read is computed from *original*. Values in ID3 change by
    *id3_steps* when given, and the candidate records their total change.
    """
    before = _read_replaygain(original)
    if not before:
        return
    id3_steps = steps if id3_steps is None else id3_steps
    ape: dict[str, bytes | None] = {}
    added = []
    for (container, name, kind), texts in before.items():
        adjusted = [_adjust_replaygain_text(name, text, steps) for text in texts]
        if container == "APE" and kind == TEXT and adjusted != texts:
            ape[name] = "\0".join(adjusted).encode()
    in_id3 = any(key[0] == "ID3" for key in before)
    if in_id3:
        ape[REPLAYGAIN_RECORD_TAG.lower()] = None
        total = read_replaygain_record(original) + id3_steps
        if total:
            added.append((REPLAYGAIN_RECORD_TAG, b"%+d" % total))
    if ape:
        _edit_ape_items(candidate, ape, added)
    if in_id3:
        _adjust_id3_replaygain(original, candidate, id3_steps)


def _replaygain_text_matches(name, before, after, steps):
    """Check one value numerically, independently of how it was formatted."""
    if before == after and _parse_replaygain(name, before) is None:
        return True
    # mp3rgain can also adjust APE values that LUFSpot does not, such as "1e1 dB".
    try:
        old, new = (float(re.sub(r"(?i)\s*dB\s*$", "", text)) for text in (before, after))
    except ValueError:
        return False
    expected = (old - steps * EXACT_STEP_DB if name.lower().endswith("_gain")
                else old * 2 ** (steps / 4))
    decimals = re.search(r"\.([0-9]*)", after)
    rounding = min(0.05, 0.5 * 10 ** -len(decimals[1] if decimals else "")) if steps else 0
    return abs(new - expected) <= rounding + 1e-6


def _compare_replaygain(original, result, steps, id3_steps=None):
    """Return the names of ReplayGain values that did not change as expected.

    Values in ID3 must reflect *id3_steps* when given.
    """
    id3_steps = steps if id3_steps is None else id3_steps
    before, after = _read_replaygain(original), _read_replaygain(result)
    changed = {key for key in before.keys() | after.keys()
               if len(before.get(key, ())) != len(after.get(key, ()))}
    for key in before.keys() - changed:
        for old, new in zip(before[key], after[key], strict=True):
            if not _replaygain_text_matches(key[1], old, new, id3_steps if key[0] == "ID3" else steps):
                changed.add(key)
    return sorted(f"{key[0]} {key[1]}" for key in changed)


def _replaygain_warnings(original, result):
    """Warn when a verified output still has an unreadable, unadjusted value."""
    before, after = _read_replaygain(original), _read_replaygain(result)
    if any(old == new and _parse_replaygain(key[1], old) is None
           for key in before for old, new in zip(before[key], after.get(key, ()))):
        return ["Some ReplayGain values could not be adjusted and were left unchanged."]
    return []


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


def _decodes_identically(first, second, tools, duration=None):
    """Whether two files decode to exactly the same samples at the same rate."""
    if _get_sample_rate(first, tools) != _get_sample_rate(second, tools):
        return False
    with contextlib.closing(_decode_raw_stream(first, tools, duration)) as first_stream, \
            contextlib.closing(_decode_raw_stream(second, tools, duration)) as second_stream:
        decoded = False
        for a_chunk, b_chunk in itertools.zip_longest(first_stream, second_stream):
            if a_chunk != b_chunk:
                return False
            decoded = True
    return decoded


def _chunk_matches_gain(a_chunk, b_chunk, gain, abs_tol=REENCODE_ABS_TOL):
    """Return whether every float32 sample of *b_chunk* is *a_chunk* times *gain*.

    Double precision and one rounding per step match the scalar expression
    ``abs(b - a * gain) <= abs_tol + REENCODE_REL_TOL * abs(a * gain)`` exactly.
    """
    # The C calls trust this count, so unequal buffers would be read out of bounds.
    if len(a_chunk) != len(b_chunk) or len(a_chunk) % 4:
        return False
    count = len(a_chunk) // 4
    expected = (ctypes.c_double * count)()
    difference = (ctypes.c_double * count)()
    result = ctypes.c_double()

    _VDSP.vDSP_vspdp(a_chunk, 1, expected, 1, count)
    _VDSP.vDSP_vspdp(b_chunk, 1, difference, 1, count)
    _VDSP.vDSP_vsmulD(expected, 1, ctypes.c_double(gain), expected, 1, count)
    _VDSP.vDSP_vsubD(expected, 1, difference, 1, difference, 1, count)

    # vDSP_maxvD can skip NaN, so it must not be the check for it. A NaN or
    # infinity in either stream makes its difference, and so this sum,
    # non-finite. Finite float32 samples cannot overflow the double sum.
    _VDSP.vDSP_svemgD(difference, 1, result, count)
    if not math.isfinite(result.value):
        return False

    # Subtract each sample's tolerance; anything left above zero exceeds it.
    _VDSP.vDSP_vabsD(difference, 1, difference, 1, count)
    _VDSP.vDSP_vabsD(expected, 1, expected, 1, count)
    _VDSP.vDSP_vsmulD(expected, 1, ctypes.c_double(REENCODE_REL_TOL), expected, 1, count)
    _VDSP.vDSP_vsaddD(expected, 1, ctypes.c_double(abs_tol), expected, 1, count)
    _VDSP.vDSP_vsubD(expected, 1, difference, 1, difference, 1, count)
    _VDSP.vDSP_maxvD(difference, 1, result, count)
    return result.value <= 0


def no_reencode_detected(original, result, expected_gain_db, tools, duration=None, *, sample_rates=None,
                         reversible=False):
    """Confirm the change is pure multiplicative gain, i.e. no re-encode.

    Returns True if no re-encode detected, False if re-encode detected,
    or None if the check could not be completed (e.g. I/O error).

    Uses streaming chunked comparison to avoid loading full decoded audio
    into memory. Compares at native sample rate (no resampling).

    Pass *reversible* only when _require_reversible() must also accept *result*
    before it is used. The comparison then allows for decoder rounding.
    """
    try:
        orig_sr, result_sr = sample_rates if sample_rates is not None else (
            _get_sample_rate(original, tools), _get_sample_rate(result, tools),
        )
        if orig_sr != result_sr:
            return False  # Sample rate change = re-encode
        # This API accepts the nominal gain shown in results. Recover the
        # integer step count to compare the exact MP3 multiplier.
        g = 2 ** (expected_gain_db / STEP_DB / 4.0)
        abs_tol = REVERSIBLE_ABS_TOL * max(1, g) if reversible else REENCODE_ABS_TOL
        sample_count = 0
        orig_stream = _decode_raw_stream(original, tools, duration=duration)
        result_stream = _decode_raw_stream(result, tools, duration=duration)
        try:
            for a_chunk, b_chunk in itertools.zip_longest(
                orig_stream, result_stream, fillvalue=None
            ):
                if a_chunk is None or b_chunk is None:
                    return False
                if not _chunk_matches_gain(a_chunk, b_chunk, g, abs_tol):
                    return False
                sample_count += len(a_chunk) // 4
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


def _compare_id3_frames(original, result, steps=0, restoring=None):
    """Compare ID3 frames between original and result using mutagen.

    ReplayGain gains and peaks must reflect the signed gain *steps*. When
    *restoring* is given, also check LUFSpot's record of the changes in ID3: a
    restore must reverse and remove it, and any other change must add to it.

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
    id3_steps = steps
    if restoring is not None:
        record = read_replaygain_record(original)
        id3_steps = _id3_undo_steps(original, steps) if restoring else steps
        in_id3 = any(key[0] == "ID3" for key in _read_replaygain(original))
        if (in_id3 or restoring) and read_replaygain_record(result) != (0 if restoring else record + steps):
            return False, [], [REPLAYGAIN_RECORD_TAG]
    wrong_replaygain = _compare_replaygain(original, result, steps, id3_steps)
    if wrong_replaygain:
        return False, [], wrong_replaygain
    if orig_id3 is None and result_id3 is None:
        return True, [], []
    if orig_id3 is None or result_id3 is None:
        return False, ["ID3 header missing"], []

    # Frames that are allowed to change (gain undo tags, encoder info)
    ignore_frame_ids = {
        "TXXX:mp3gain_undo",
        "TXXX:mp3gain_minmax",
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

    # _compare_replaygain has already checked these frames.
    replaygain_ids = {frame_id for frame_id in orig_frames
                      if frame_id.startswith("TXXX:") and frame_id[5:].lower() in REPLAYGAIN_TAGS}
    ignore_frame_ids |= replaygain_ids

    missing = []
    changed = []
    if replaygain_ids and orig_id3.version != result_id3.version:
        changed.append("ID3 version")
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

    Boosts must stay below the peak ceiling. Restoring sets ``plan["reapplied"]`` to
    a copy of *result* with the undone change applied again. The original may exceed
    the ceiling, so restoring checks the peak shift instead. Normalizing sets
    ``plan["reversible"]`` because _require_reversible() must also accept *result*.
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
        if plan["steps"] > 0 and not plan.get("reapplied"):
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
        meta_ok, missing_frames, changed_frames = _compare_id3_frames(
            original, result, plan["steps"], restoring=bool(plan.get("reapplied")))
        checks["metadata_ok"] = meta_ok
        checks["metadata_missing_frames"] = missing_frames
        checks["metadata_changed_frames"] = changed_frames
    else:
        checks["metadata_ok"] = False
        checks["metadata_missing_frames"] = ["metadata verifier unavailable"]

    # Decoder rounding can exceed the strict sample tolerance. Restoring compares equal
    # gains instead, and normalizing must also prove that the change can be undone.
    # Restoring still runs the tolerant check, because it rejects non-finite samples.
    reapplied = plan.get("reapplied")
    duration = _max_audio_duration(o_probe.get("duration"), r_probe.get("duration"))
    reencode = no_reencode_detected(
        original, reapplied or result, 0 if reapplied else plan["steps"] * STEP_DB, tools,
        duration=duration,
        sample_rates=(o_probe.get("sample_rate"), r_probe.get("sample_rate")),
        reversible=plan.get("reversible", False),
    )
    checks["no_reencode"] = reencode is True and (
        not reapplied or _decodes_identically(original, reapplied, tools, duration))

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

def _blank_row(input_path, target_lufs=TARGET_LUFS):
    """Build an empty result row. Restoring has no target, so it passes None."""
    return {
        "target_lufs": "" if target_lufs is None else "%g" % validate_target_lufs(target_lufs),
        "input_path": input_path,
        "original_lufs": "",
        "original_tp": "",
        "ideal_gain_db": "",
        "peak_limited_max_gain_db": "",
        "actual_mp3_gain_db": "",
        "resulting_lufs": "",
        "resulting_tp": "",
        "can_restore": False,
        "status": "",
        "reason": "",
        "warnings": "",
    }


def _failed_row(src, error, target_lufs=TARGET_LUFS):
    """Build a result row marking a file as failed with the given error."""
    row = _blank_row(src, target_lufs)
    row["status"] = "FAILED"
    row["warnings"] = str(error)
    return row


def _skip_reason(src):
    """Return the (status, warning) for a path that is not an MP3 file, or None."""
    if not src.lower().endswith(".mp3"):
        return "SKIPPED_NOT_MP3", "The filename does not end in .mp3."
    if not os.path.isfile(src):
        return "SKIPPED_NOT_FOUND", "The input file is missing or is not a regular file."
    return None


def _measure_input(src, tools, analysis_cache=None):
    """Return a successful analysis with the fingerprint of the bytes it measured.

    *analysis_cache* maps input paths to fingerprinted entries. Reuse always
    requires a matching stat and SHA-256 fingerprint.
    """
    try:
        before = input_fingerprint(src)
        cached = cached_analysis_for(src, analysis_cache, current_fingerprint=before)
        a = dict(cached if cached else analyze(src, tools))
        if input_fingerprint(src) != before:
            raise ToolError("The input file changed during analysis. Analyze it again.")
    except OSError as exc:
        raise _filesystem_tool_error("Could not analyze the input file", exc, access="input") from exc
    if not a["ok"]:
        raise ToolError(a["error"])
    a["_fingerprint"] = before
    return a


def _validate_and_plan(src, tools, analysis_cache=None, target_lufs=TARGET_LUFS):
    """Shared validation, analysis, and gain planning for process/preview.

    Returns ``(row, analysis, plan, warn)`` on success where *row* has the
    common fields filled in.  On early failure (non-MP3, missing file,
    analysis error) returns ``(row, None, None, None)`` with *row*'s status
    already set.
    """
    target_lufs = validate_target_lufs(target_lufs)
    row = _blank_row(src, target_lufs)
    skipped = _skip_reason(src)
    if skipped:
        row["status"], row["warnings"] = skipped
        return row, None, None, None

    try:
        a = _measure_input(src, tools, analysis_cache)
    except ToolError as exc:
        row["status"] = "FAILED"
        row["warnings"] = str(exc)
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
    row["can_restore"] = can_restore(src)
    warn = list(plan.warnings)
    return row, a, plan, warn


def _require_verified(real, candidate, a, steps, tools, *, reapplied=None, reversible=False):
    ok, checks = verify(
        real, candidate,
        {"steps": steps, "orig_lufs": a["integrated_lufs"], "orig_tp": a["true_peak_dbtp"],
         "reapplied": reapplied, "reversible": reversible},
        tools, original_probe=a.get("probe_info"),
    )
    if not ok:
        readable_names = {
            "codec_mp3": "audio format", "sample_rate_same": "sample rate",
            "bitrate_same": "bitrate", "frame_count_same": "frame count",
            "reanalyze_ok": "loudness measurement", "gain_matches": "gain change",
            "true_peak_safe": "true peak", "metadata_ok": "metadata",
            "no_reencode": "decoded audio",
        }
        raise ToolError("Verification failed: "
                        + ", ".join(readable_names.get(key, key) for key, value in checks.items() if value is False)
                        + ". The file was not changed.")
    return checks


def _failure_message(exc, src, a):
    if a is not None:
        # An edit during the run can surface as any check failing; name the cause.
        try:
            changed = input_fingerprint(src) != a["_fingerprint"]
        except (OSError, ToolError):
            changed = True
        if changed:
            return INPUT_CHANGED
    if isinstance(exc, OSError):
        exc = _filesystem_tool_error("Could not process the file", exc,
                                     access="input" if exc.filename == src else "unknown")
    return str(exc)


def process_file(src, tools, analysis_cache=None, target_lufs=TARGET_LUFS):
    """Normalize a single file in place. Returns a result row dict."""
    row, a, plan, warn = _validate_and_plan(src, tools, analysis_cache=analysis_cache,
                                          target_lufs=target_lufs)
    # Gain and result fields describe only completed changes.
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

    real = a["_fingerprint"]["canonical_path"]
    try:
        _require_replaceable(real)
        _require_supported_tags(real)
        with _work_folder(real, warn) as folder:
            candidate = os.path.join(folder, "candidate.mp3")
            apply_lossless_gain(real, candidate, plan.steps, tools)
            checks = _require_verified(real, candidate, a, plan.steps, tools, reversible=True)
            _require_reversible(real, candidate, plan.steps, folder, tools,
                                a["probe_info"].get("duration"))
            warn.extend(_replaygain_warnings(real, candidate))
            _swap_into_place(candidate, src, a["_fingerprint"])
        row["actual_mp3_gain_db"] = "%+.2f" % (plan.steps * STEP_DB)
        row["resulting_lufs"] = "%.2f" % checks["resulting_lufs"]
        row["resulting_tp"] = "%.2f" % checks["resulting_tp"]
        row["can_restore"] = can_restore(real)
        row["status"] = resolve_status(plan, phase="apply")
        row["reason"] = plan.applied_reason or plan.reason
    except Exception as exc:  # A single failed file must not abort its batch.
        row["status"] = "FAILED"
        warn.append(_failure_message(exc, src, a))
    row["warnings"] = "; ".join(warn)
    return row


def restore_file(src, tools, analysis_cache=None):
    """Undo a file's recorded gain changes in place. Returns a result row dict."""
    row = _blank_row(src, None)
    skipped = _skip_reason(src)
    if skipped:
        row["status"], row["warnings"] = skipped
        return row

    warn: list[str] = []
    a = None
    try:
        real = os.path.realpath(src)
        _require_replaceable(real)
        _require_supported_tags(real)
        undo = read_undo_steps(real)
        if undo is None:
            raise ToolError("The file has no undo information, so there is nothing to restore.")
        if undo == (0, 0):
            raise ToolError("The file is already at its original level.")
        if undo[0] != undo[1]:
            raise ToolError("The file's undo information changes the left and right channels differently. "
                            "LUFSpot cannot restore it.")
        steps = undo[0]
        row["can_restore"] = True
        a = _measure_input(src, tools, analysis_cache)
        row["original_lufs"] = "%.2f" % a["integrated_lufs"]
        row["original_tp"] = "%.2f" % a["true_peak_dbtp"]
        with _work_folder(real, warn) as folder:
            candidate = os.path.join(folder, "candidate.mp3")
            undo_lossless_gain(real, candidate, tools)
            reapplied = os.path.join(folder, "reapplied.mp3")
            apply_lossless_gain(candidate, reapplied, -steps, tools)
            checks = _require_verified(real, candidate, a, steps, tools, reapplied=reapplied)
            if read_undo_steps(candidate) is not None:
                raise ToolError("The gain tool did not finish undoing the change. The file was not changed.")
            warn.extend(_replaygain_warnings(real, candidate))
            _swap_into_place(candidate, src, a["_fingerprint"])
        row["actual_mp3_gain_db"] = "%+.2f" % (steps * STEP_DB)
        row["resulting_lufs"] = "%.2f" % checks["resulting_lufs"]
        row["resulting_tp"] = "%.2f" % checks["resulting_tp"]
        row["can_restore"] = False
        row["status"] = "RESTORED"
        row["reason"] = "Applied %+.1f dB to undo earlier gain changes." % (steps * STEP_DB)
    except Exception as exc:  # A single failed file must not abort its batch.
        row["status"] = "FAILED"
        warn.append(_failure_message(exc, src, a))
    row["warnings"] = "; ".join(warn)
    return row


PREVIEW_COLUMNS = [
    "input_path", "target_lufs", "original_lufs", "original_tp",
    "ideal_gain_db", "peak_limited_max_gain_db", "actual_mp3_gain_db",
    "can_restore", "status", "reason", "warnings",
]


def preview_file(src, tools, analysis_cache=None, target_lufs=TARGET_LUFS):
    """Analyze a single file and return a plan without applying changes.

    Returns a result-row-style dict with analysis results and the planned
    gain step, but never modifies any file.
    """
    row, a, plan, warn = _validate_and_plan(src, tools, analysis_cache=analysis_cache,
                                          target_lufs=target_lufs)
    if a is None:
        return row

    row["status"] = resolve_status(plan, phase="preview")
    row["reason"] = plan.reason
    row["warnings"] = "; ".join(warn)
    row["_analysis_cache_entry"] = make_analysis_cache_entry(src, a)
    return row


def _is_work_path(path):
    return any(part.endswith(WORK_SUFFIX) for part in path.split(os.sep))


def _collect_items(paths):
    """Walk *paths* and return every distinct file found, MP3 or otherwise."""
    items = []
    seen: set[object] = set()

    def add(path):
        try:
            info = os.stat(path)
            identity: object = (info.st_dev, info.st_ino)
        except OSError:
            identity = os.path.realpath(path)
        if identity not in seen:
            seen.add(identity)
            items.append(path)

    for original in paths:
        _check_cancelled()
        p = os.path.abspath(original)
        if _is_work_path(p):
            continue
        if not os.path.isdir(p):
            add(p)
            continue
        for root, dirs, names in os.walk(p, followlinks=False):
            _check_cancelled()
            dirs[:] = sorted(name for name in dirs if not _is_work_path(name))
            for name in sorted(names):
                _check_cancelled()
                if not _is_work_path(name):
                    add(os.path.join(root, name))
    return items


def _run_batch(paths, worker_fn, max_workers, on_progress=None, on_result=None, target_lufs=TARGET_LUFS,
               on_start=None):
    """Run ``worker_fn(path)`` over *paths* with optional parallelism.

    Returns a list of result-row dicts in the same order. *target_lufs* only
    labels the rows of files whose worker raised.

    If *on_result* is provided it is invoked as
    ``on_result(row, current, total)`` once per file after the worker
    returns (or fails), carrying the completed row.  This lets callers
    stream per-file results live instead of waiting for the whole batch
    to finish — so a cancelled run still preserves whatever was done.

    *on_start* is invoked as ``on_start(path)`` once per file, before its
    worker runs. All callbacks share one lock, so they never overlap.
    """
    total = len(paths)
    if total == 0:
        return []

    if max_workers is None:
        cpu_count = os.cpu_count() or 2
        max_workers = min(max(1, (cpu_count + 1) // 2), total, 4)

    _done = [0]
    _lock = threading.Lock()

    def _run_one(fp):
        _check_cancelled()
        if on_start:
            with _lock:
                try:
                    on_start(fp)
                except Exception:  # noqa: BLE001 - observers cannot change a file's outcome
                    pass
        try:
            row = worker_fn(fp)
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
        return [_run_one(path) for path in paths]

    rows = [None] * total
    with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as pool:
        pending: dict[concurrent.futures.Future, int] = {}
        next_index = 0
        while next_index < total or pending:
            _check_cancelled()
            while next_index < total and len(pending) < max_workers:
                _check_cancelled()
                pending[pool.submit(_run_one, paths[next_index])] = next_index
                next_index += 1
            done, _ = concurrent.futures.wait(
                pending, timeout=0.1, return_when=concurrent.futures.FIRST_COMPLETED,
            )
            for future in done:
                idx = pending.pop(future)
                try:
                    rows[idx] = future.result()
                except Exception as exc:
                    rows[idx] = _failed_row(paths[idx], "Could not process the file: " + str(exc), target_lufs)

    return rows


def preview_paths(paths, tools, max_workers=None, on_progress=None,
                  on_result=None, analysis_cache=None, target_lufs=TARGET_LUFS, on_start=None):
    """Analyze files and folders without changing them. Returns result rows.

    *analysis_cache* maps canonical input paths to fingerprinted entries
    from a prior preview. Matching stat and SHA-256 checks are required
    before reusing source measurements.
    """
    target_lufs = validate_target_lufs(target_lufs)
    return _run_batch(
        _collect_items(paths),
        lambda path: preview_file(path, tools, analysis_cache=analysis_cache, target_lufs=target_lufs),
        max_workers, on_progress, on_result, target_lufs, on_start,
    )


def process_paths(paths, tools, max_workers=None, on_progress=None,
                  on_result=None, analysis_cache=None, target_lufs=TARGET_LUFS, on_start=None):
    """Normalize files and folders in place. Returns result rows.

    *analysis_cache* follows the same rules as in preview_paths().
    """
    target_lufs = validate_target_lufs(target_lufs)
    return _run_batch(
        _collect_items(paths),
        lambda path: process_file(path, tools, analysis_cache=analysis_cache, target_lufs=target_lufs),
        max_workers, on_progress, on_result, target_lufs, on_start,
    )


def restore_paths(paths, tools, max_workers=None, on_progress=None,
                  on_result=None, analysis_cache=None, on_start=None):
    """Undo recorded gain changes in files and folders. Returns result rows.

    *analysis_cache* follows the same rules as in preview_paths().
    """
    return _run_batch(
        _collect_items(paths),
        lambda path: restore_file(path, tools, analysis_cache=analysis_cache),
        max_workers, on_progress, on_result, None, on_start,
    )


# ---------------------------------------------------------------------------
# Result helpers
# ---------------------------------------------------------------------------

RESULT_COLUMNS = [
    "input_path", "target_lufs", "original_lufs", "original_tp",
    "ideal_gain_db", "peak_limited_max_gain_db", "actual_mp3_gain_db",
    "resulting_lufs", "resulting_tp", "can_restore", "status", "reason", "warnings",
]


def summarize(rows: list[dict[str, Any]]) -> tuple[dict[str, int], str]:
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
    restored = counts.get("RESTORED", 0)

    skipped = counts.get("SKIPPED_NOT_MP3", 0) + counts.get("SKIPPED_NOT_FOUND", 0)
    failed = counts.get("FAILED", 0)

    # Warnings: files with warnings in success/ready states
    warning_statuses = (
        "READY", "CAP_READY", "CAP_NORMAL", "NORMAL",
        "NORMALIZED", "CAP_NORMALIZED", "ALREADY_CAP_NORMAL", "ALREADY_NORMAL", "RESTORED",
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
    if restored:
        parts.append("%d restored" % restored)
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
