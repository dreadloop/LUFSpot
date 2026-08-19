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
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lufspot_core as C  # noqa: E402


def _decode_drop_args(args):
    """macOS may hand us file:// URLs or plain POSIX paths; accept both."""
    out = []
    for a in args:
        if a.startswith("file://"):
            from urllib.parse import unquote, urlparse
            out.append(unquote(urlparse(a).path))
        else:
            out.append(a)
    return out


def _escape_applescript(s):
    """Escape a string for embedding in an AppleScript quoted string."""
    return s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r", "\\r")


def _notify(title, message, alert_if_problem=False):
    """Show a completion notification, best-effort and platform-aware.

    macOS: osascript notification (+ alert dialog on problems).
    Linux: notify-send. Other platforms: no-op. Never raises.
    """
    safe_msg = _escape_applescript(message)
    safe_title = _escape_applescript(title)
    try:
        if sys.platform == "darwin":
            subprocess.run(
                ["osascript", "-e",
                 'display notification "%s" with title "%s"' % (safe_msg, safe_title)],
                check=False)
            if alert_if_problem:
                subprocess.run(
                    ["osascript", "-e",
                     'display dialog "%s" buttons {"OK"} default button "OK" '
                     'with title "%s"' % (safe_msg, safe_title)],
                    check=False)
        elif sys.platform.startswith("linux"):
            subprocess.run(["notify-send", safe_title, safe_msg], check=False)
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
    paths = []
    for a in args:
        if a == "--no-notify":
            no_notify = True
        elif a == "--dry-run":
            dry_run = True
        elif a == "--progress":
            progress = True
        else:
            paths.append(a)
    args = paths
    if not args:
        _notify(
            "LUFSpot",
            "Drop MP3 files or folders onto the LUFSpot icon to normalize "
            "them for Spotify Local Files.",
            alert_if_problem=True,
        )
        return 0

    try:
        tools = C.find_tools()
    except C.ToolError as exc:
        _notify("LUFSpot — setup needed", str(exc), alert_if_problem=True)
        return 1

    if dry_run:
        def _emit_progress(current, total, path, status):
            print(json.dumps({
                "type": "progress",
                "current": current,
                "total": total,
                "file": os.path.basename(path),
                "path": path,
                "status": status,
            }), flush=True)

        try:
            preview_rows, output_root = C.preview_paths(
                args, tools,
                on_progress=_emit_progress if progress else None,
            )
        except Exception as exc:  # noqa: BLE001
            _notify("LUFSpot — error", str(exc), alert_if_problem=True)
            print(json.dumps({
                "type": "error",
                "error": str(exc),
            }, ensure_ascii=False))
            return 1

        counts = {}
        for r in preview_rows:
            counts[r["status"]] = counts.get(r["status"], 0) + 1
        result = {
            "type": "result",
            "output_root": output_root,
            "files": [
                {k: v for k, v in r.items() if k in C.PREVIEW_COLUMNS}
                for r in preview_rows
            ],
            "summary": counts,
        }
        print(json.dumps(result, ensure_ascii=False))
        return 0

    def _emit_progress(current, total, path, status):
        print(json.dumps({
            "type": "progress",
            "current": current,
            "total": total,
            "file": os.path.basename(path),
            "path": path,
            "status": status,
        }), flush=True)

    try:
        rows, output_root = C.process_paths(
            args, tools,
            on_progress=_emit_progress if progress else None,
        )
    except Exception as exc:  # noqa: BLE001
        _notify("LUFSpot — error", str(exc), alert_if_problem=True)
        return 1

    os.makedirs(output_root, exist_ok=True)
    stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
    report_path = os.path.join(output_root, "LUFSpot_report_%s.csv" % stamp)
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

    full = "%s\n\nOutput: %s\nReport: %s" % (summary, output_root, report_path)
    if not no_notify:
        _notify("LUFSpot", summary, alert_if_problem=(failures > 0 or warnings > 0))

    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
