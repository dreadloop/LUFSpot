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
import json
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lufspot_core as C  # noqa: E402

APP_NAME = "LUFSpot"
VERSION = "1.0"


def _print_usage(file=sys.stdout):
    print(f"""Usage: {APP_NAME.lower()}_cli.py [OPTIONS] <paths...>

Options:
  --dry-run          Preview changes without modifying files
  --progress         Stream progress as JSON lines (to stderr)
  --no-notify        Suppress macOS/Linux notifications
  --cache-json PATH  Path to analysis cache JSON (apply only)
  --output-dir PATH  Output directory for normalized files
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
    if not isinstance(cache, dict):
        return False
    for _, entry in cache.items():
        if not isinstance(entry, dict):
            return False
        if not isinstance(entry.get("ok"), bool):
            return False
        if entry["ok"]:
            if not isinstance(entry.get("integrated_lufs"), (int, float)):
                return False
            if not isinstance(entry.get("true_peak_dbtp"), (int, float)):
                return False
            if not isinstance(entry.get("probe_info"), dict):
                return False
    return True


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
    # Separate known CLI flags from positional file/folder paths in a single
    # pass.  This avoids the earlier pattern of `in`-checks + list rebuilds,
    # which would also strip a file whose literal name happens to be e.g.
    # "--dry-run".  Known flags must start with "--" and match exactly.
    no_notify = False
    dry_run = False
    progress = False
    cache_json = None
    output_dir = None
    show_help = False
    show_version = False
    paths = []
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--no-notify":
            no_notify = True
        elif a == "--dry-run":
            dry_run = True
        elif a == "--progress":
            progress = True
        elif a == "--cache-json" and i + 1 < len(args):
            cache_json = args[i + 1]
            i += 1
        elif a == "--output-dir" and i + 1 < len(args):
            output_dir = args[i + 1]
            i += 1
        elif a in ("-h", "--help"):
            show_help = True
        elif a == "--version":
            show_version = True
        else:
            paths.append(a)
        i += 1

    if show_help:
        _print_usage(sys.stdout)
        return 0
    if show_version:
        print(f"{APP_NAME} {VERSION}")
        return 0

    args = paths
    if not args:
        _print_usage(sys.stderr)
        return 1

    try:
        tools = C.find_tools()
    except C.ToolError as exc:
        _notify(f"{APP_NAME} \u2014 setup needed", str(exc), alert_if_problem=True)
        return 1

    analysis_cache = None
    if cache_json and not dry_run:
        try:
            with open(cache_json, encoding="utf-8") as f:
                loaded_cache = json.load(f)
            if _validate_analysis_cache(loaded_cache):
                analysis_cache = loaded_cache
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
                args, tools,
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
        }
        print(json.dumps(result, ensure_ascii=False))
        return 0

    try:
        rows, output_root = C.process_paths(
            args, tools,
            on_progress=_emit_progress if progress else None,
            analysis_cache=analysis_cache,
            on_result=_emit_file_done if progress else None,
            output_root=output_dir,
        )
    except Exception as exc:  # noqa: BLE001
        _notify(f"{APP_NAME} \u2014 error", str(exc), alert_if_problem=True)
        return 1

    os.makedirs(output_root, exist_ok=True)
    stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
    report_path = os.path.join(output_root, f"{APP_NAME}_report_{stamp}.csv")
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
    }, ensure_ascii=False)
    print(result_line)

    if not no_notify:
        _notify(APP_NAME, summary, alert_if_problem=(failures > 0 or warnings > 0))

    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
