#!/usr/bin/env python3
"""
LUFSpot droplet backend.

Entry point invoked by the macOS .app launcher (and usable from Terminal).
Takes dropped file/folder paths, normalizes them, writes a CSV report, and
shows a macOS notification / dialog.

No Terminal interaction is required for normal use.
"""

from __future__ import annotations

import datetime
import importlib.metadata
import json
import os
import re
import subprocess
import sys
import uuid
from typing import Any

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lufspot_core as C  # noqa: E402

APP_NAME = "LUFSpot"


def _resolve_version() -> str:
    """Resolve the project version, including the generated app-bundle value."""
    try:
        bundled_version = importlib.import_module("_lufspot_version")
    except ModuleNotFoundError:
        try:
            return importlib.metadata.version("lufspot")
        except importlib.metadata.PackageNotFoundError:
            pyproject = os.path.join(os.path.dirname(os.path.dirname(__file__)), "pyproject.toml")
            try:
                with open(pyproject, encoding="utf-8") as project_file:
                    match = re.search(r'^version\s*=\s*"([^"]+)"', project_file.read(), re.MULTILINE)
            except OSError:
                match = None
            return match.group(1) if match else "development"
    return str(bundled_version.VERSION)


VERSION = _resolve_version()


def _print_usage(file=sys.stdout):
    print(f"""Usage: {APP_NAME.lower()}_cli.py [OPTIONS] <paths...>

Options:
  --dry-run          Preview changes without modifying files
  --progress         Stream progress as JSON lines (to stderr)
  --no-notify        Suppress macOS/Linux notifications
  --cache-json PATH  Path to analysis cache JSON (apply only)
  --output-dir PATH  Output directory for normalized files
  --check-dependencies
                     Verify required external tools and exit
  -h, --help         Show this help message and exit
  --version          Show version and exit""", file=file)


def _decode_drop_args(args):
    """macOS may hand us file:// URLs or plain POSIX paths; accept both.

    Handles file://host/path (RFC 8089) by converting to local path.
    For non-localhost hosts, logs a warning since remote file:// URLs
    are rarely accessible locally.
    """
    from urllib.parse import unquote, urlparse
    out = []
    for a in args:
        if a.startswith("file://"):
            parsed = urlparse(a)
            path = unquote(parsed.path)
            netloc = parsed.netloc
            if netloc and netloc not in ("", "localhost", "127.0.0.1", "[::1]"):
                # file://host/path - remote host, unlikely to be accessible locally
                # Log warning but use path anyway (may work via network mount)
                print(json.dumps({
                    "type": "warning",
                    "message": f"file:// URL references remote host '{netloc}'; path may not be accessible locally"
                }, ensure_ascii=False), file=sys.stderr)
            out.append(path)
        else:
            out.append(a)
    return out


def _validate_analysis_cache(cache: dict) -> bool:
    """Validate that cache has the expected structure for analysis results.

    Expected keys per file: 'ok' (bool), 'integrated_lufs' (float),
    'true_peak_dbtp' (float), 'probe_info' (dict).
    """
    if not isinstance(cache, dict) or cache.get("version") != C.ANALYSIS_CACHE_VERSION:
        return False
    entries = cache.get("entries")
    if not isinstance(entries, dict):
        return False
    for path, entry in entries.items():
        if not isinstance(path, str) or not isinstance(entry, dict):
            return False
        fingerprint = entry.get("fingerprint")
        analysis = entry.get("analysis")
        if not isinstance(fingerprint, dict) or not isinstance(analysis, dict):
            return False
        if not all(key in fingerprint for key in ("canonical_path", "size", "mtime_ns", "sha256")):
            return False
        if not isinstance(analysis.get("ok"), bool):
            return False
        if analysis["ok"]:
            if not isinstance(analysis.get("integrated_lufs"), (int, float)):
                return False
            if not isinstance(analysis.get("true_peak_dbtp"), (int, float)):
                return False
            if not isinstance(analysis.get("probe_info"), dict):
                return False
    return True


def _parse_args(args):
    """Parse options anywhere, with ``--`` protecting literal path names."""
    config: dict[str, Any] = {
        "no_notify": False, "dry_run": False, "progress": False,
        "cache_json": None, "output_dir": None, "show_help": False,
        "show_version": False, "check_dependencies": False, "paths": [],
    }
    value_options = {"--cache-json": "cache_json", "--output-dir": "output_dir"}
    switches = {
        "--no-notify": "no_notify", "--dry-run": "dry_run",
        "--progress": "progress", "-h": "show_help", "--help": "show_help",
        "--version": "show_version", "--check-dependencies": "check_dependencies",
    }
    positional_only = False
    i = 0
    while i < len(args):
        arg = args[i]
        if not positional_only and arg == "--":
            positional_only = True
        elif not positional_only and arg in switches:
            config[switches[arg]] = True
        elif not positional_only and arg in value_options:
            if i + 1 >= len(args):
                raise ValueError(f"{arg} requires a path")
            i += 1
            config[value_options[arg]] = args[i]
        elif not positional_only and arg.startswith("-"):
            raise ValueError(f"unknown option: {arg}")
        else:
            paths: list[str] = config["paths"]
            paths.append(arg)
        i += 1
    return config


def _notify(title, message, alert_if_problem=False):
    """Show a completion notification, best-effort and platform-aware.

    macOS: osascript notification (+ alert dialog on problems).
    Linux: notify-send. Other platforms: no-op. Never raises.
    """
    try:
        if sys.platform == "darwin":
            display_notif = (
                'on run argv\n'
                '  display notification (item 2 of argv) with title (item 1 of argv)\n'
                'end run'
            )
            subprocess.run(
                ["osascript", "-e", display_notif, "--", title, message],
                check=False)
            if alert_if_problem:
                display_dialog = (
                    'on run argv\n'
                    '  display dialog (item 2 of argv) buttons {"OK"} default button "OK" '
                    'with title (item 1 of argv)\n'
                    'end run'
                )
                subprocess.run(
                    ["osascript", "-e", display_dialog, "--", title, message],
                    check=False)
        elif sys.platform.startswith("linux"):
            subprocess.run(["notify-send", title, message], check=False)
        # else: no notification backend available; ignore.
    except Exception:  # noqa: BLE001 - never let UI break processing
        pass


def main(argv):
    args = _decode_drop_args(argv[1:])
    try:
        config = _parse_args(args)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        _print_usage(sys.stderr)
        return 2

    no_notify = config["no_notify"]
    dry_run = config["dry_run"]
    progress = config["progress"]
    cache_json = config["cache_json"]
    output_dir = config["output_dir"]
    show_help = config["show_help"]
    show_version = config["show_version"]
    check_dependencies = config["check_dependencies"]
    paths = config["paths"]

    if show_help:
        _print_usage(sys.stdout)
        return 0
    if show_version:
        print(f"{APP_NAME} {VERSION}")
        return 0

    if not paths and not check_dependencies:
        _print_usage(sys.stderr)
        return 1

    C.install_signal_handlers()

    try:
        tools = C.find_tools()
    except C.ToolError as exc:
        print(json.dumps({
            "type": "error",
            "error": str(exc),
        }, ensure_ascii=False), file=sys.stderr)
        if not check_dependencies and not no_notify:
            _notify(f"{APP_NAME} \u2014 setup needed", str(exc), alert_if_problem=True)
        return 1
    if check_dependencies:
        print(json.dumps({"type": "dependencies", "ok": True}))
        return 0

    analysis_cache = None
    if cache_json and not dry_run:
        try:
            with open(cache_json, encoding="utf-8") as f:
                loaded_cache = json.load(f)
            if _validate_analysis_cache(loaded_cache):
                analysis_cache = loaded_cache["entries"]
            else:
                print(json.dumps({
                    "type": "warning",
                    "message": "analysis cache has invalid structure; ignoring"
                }, ensure_ascii=False), file=sys.stderr)
        except Exception:  # noqa: BLE001
            analysis_cache = None

    def _emit_progress(current, total, path, status):
        print(json.dumps({
            "type": "progress",
            "current": current,
            "total": total,
            "file": os.path.basename(path),
            "path": path,
            "status": status,
        }), flush=True, file=sys.stderr)

    def _emit_file_done(row, current, total):
        cols = C.PREVIEW_COLUMNS if dry_run else C.REPORT_COLUMNS
        print(json.dumps({
            "type": "file_done",
            "current": current,
            "total": total,
            "row": {k: v for k, v in row.items() if k in cols},
        }, ensure_ascii=False), flush=True, file=sys.stderr)

    if dry_run:
        try:
            preview_rows, output_root = C.preview_paths(
                paths, tools,
                on_progress=_emit_progress if progress else None,
                on_result=_emit_file_done if progress else None,
                output_root=output_dir,
            )
        except Exception as exc:  # noqa: BLE001
            _notify(f"{APP_NAME} \u2014 error", str(exc), alert_if_problem=True)
            print(json.dumps({
                "type": "error",
                "error": str(exc),
            }, ensure_ascii=False), file=sys.stderr)
            return 1

        counts: dict[str, int] = {}
        for r in preview_rows:
            counts[r["status"]] = counts.get(r["status"], 0) + 1
        result = {
            "type": "result",
            "output_path": output_root,
            "files": [
                {k: v for k, v in r.items() if k in C.PREVIEW_COLUMNS}
                for r in preview_rows
            ],
            "summary": counts,
            "analysis_cache": {
                "version": C.ANALYSIS_CACHE_VERSION,
                "entries": {
                    os.path.realpath(r["input_path"]): r["_analysis_cache_entry"]
                    for r in preview_rows if r.get("_analysis_cache_entry")
                },
            },
        }
        print(json.dumps(result, ensure_ascii=False))
        return 0

    try:
        rows, output_root = C.process_paths(
            paths, tools,
            on_progress=_emit_progress if progress else None,
            analysis_cache=analysis_cache,
            on_result=_emit_file_done if progress else None,
            output_root=output_dir,
        )
    except Exception as exc:  # noqa: BLE001
        _notify(f"{APP_NAME} \u2014 error", str(exc), alert_if_problem=True)
        return 1

    os.makedirs(output_root, exist_ok=True)
    stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S_%f")
    report_path = os.path.join(output_root, f"{APP_NAME}_report_{stamp}_{uuid.uuid4().hex[:8]}.csv")
    C.write_csv(report_path, rows)

    counts, summary = C.summarize(rows)
    failures = counts.get("FAILED", 0)
    warnings = counts.get("warnings", 0)

    result_line = json.dumps({
        "type": "result",
        "summary": summary,
        "output_path": output_root,
        "report_path": report_path,
        "counts": counts,
        "files": [{key: row.get(key, "") for key in C.REPORT_COLUMNS} for row in rows],
    }, ensure_ascii=False)
    print(result_line)

    if not no_notify:
        _notify(APP_NAME, summary, alert_if_problem=(failures > 0 or warnings > 0))

    return 2 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
