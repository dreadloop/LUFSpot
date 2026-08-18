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


def _notify(title, message, alert_if_problem=False):
    """Show a completion notification, best-effort and platform-aware.

    macOS: osascript notification (+ alert dialog on problems).
    Linux: notify-send. Other platforms: no-op. Never raises.
    """
    safe_msg = message.replace('"', "'")
    safe_title = title.replace('"', "'")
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
    # --no-notify: suppress the macOS notification (used when a GUI owns UI)
    no_notify = False
    if "--no-notify" in args:
        no_notify = True
        args = [a for a in args if a != "--no-notify"]
    # --dry-run: analyze only, output JSON plan to stdout (no file modification)
    dry_run = False
    if "--dry-run" in args:
        dry_run = True
        args = [a for a in args if a != "--dry-run"]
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
        try:
            preview_rows, output_root = C.preview_paths(args, tools)
        except Exception as exc:  # noqa: BLE001
            _notify("LUFSpot — error", str(exc), alert_if_problem=True)
            return 1

        counts = {}
        for r in preview_rows:
            counts[r["status"]] = counts.get(r["status"], 0) + 1
        import json
        result = {
            "output_root": output_root,
            "files": [
                {k: v for k, v in r.items() if k in C.PREVIEW_COLUMNS}
                for r in preview_rows
            ],
            "summary": counts,
        }
        print(json.dumps(result, ensure_ascii=False))
        return 0

    try:
        rows, output_root = C.process_paths(args, tools)
    except Exception as exc:  # noqa: BLE001
        _notify("LUFSpot — error", str(exc), alert_if_problem=True)
        return 1

    os.makedirs(output_root, exist_ok=True)
    stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
    report_path = os.path.join(output_root, "LUFSpot_report_%s.csv" % stamp)
    C.write_csv(report_path, rows)

    counts, summary = C.summarize(rows)
    failures = counts.get("FAILED", 0)
    warnings = sum(1 for r in rows if r["warnings"]
                   and r["status"] in ("READY", "LIMITED_INC", "LIMITED_DONE"))

    full = "%s\n\nOutput: %s\nReport: %s" % (summary, output_root, report_path)
    if not no_notify:
        _notify("LUFSpot", summary, alert_if_problem=(failures > 0 or warnings > 0))

    # Echo to stdout for Terminal / debugging use (and for a GUI host).
    print(full)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
