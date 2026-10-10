#!/usr/bin/env python3
"""Private JSON-lines worker used only by the bundled LUFSpot AppKit app."""

from __future__ import annotations

import datetime
import json
import os
import sys
import uuid
from typing import Any, TextIO

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lufspot_core as C  # noqa: E402

PROTOCOL_VERSION = 4
OPERATIONS = {"check_dependencies", "analyze", "normalize"}


class RequestError(ValueError):
    """Raised when AppKit sends an invalid private-protocol request."""


def _emit(operation: str, event_type: str, **fields: Any) -> None:
    event = {
        "protocol_version": PROTOCOL_VERSION,
        "operation": operation,
        "type": event_type,
        **fields,
    }
    try:
        print(json.dumps(event, ensure_ascii=False), flush=True)
    except BrokenPipeError:
        # The app has closed the protocol pipe. Unwind active work and owned
        # candidates through the same cleanup path as signal cancellation.
        C.cleanup_inflight_tmps(signum=C.signal.SIGTERM)
        raise C.CancelledError() from None


def _read_request(stream: TextIO) -> dict[str, Any]:
    try:
        request = json.load(stream)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise RequestError(f"Invalid worker request: {exc}") from exc
    if not isinstance(request, dict):
        raise RequestError("Invalid worker request: expected a JSON object.")
    return request


def _validate_request(request: dict[str, Any]) -> dict[str, Any]:
    allowed = {"protocol_version", "operation", "paths", "output_dir", "analysis_cache", "content_roots", "target_lufs"}
    unknown = set(request) - allowed
    if unknown:
        raise RequestError(f"Unknown worker request field: {sorted(unknown)[0]}")
    if request.get("protocol_version") != PROTOCOL_VERSION:
        raise RequestError("The app and worker use incompatible protocol versions. Rebuild or reinstall LUFSpot.")
    operation = request.get("operation")
    if operation not in OPERATIONS:
        raise RequestError("Unknown worker operation.")

    if "target_lufs" in request and operation == "check_dependencies":
        raise RequestError("target_lufs is accepted only for audio operations")
    if operation in {"analyze", "normalize"}:
        try:
            C.validate_target_lufs(request.get("target_lufs", C.TARGET_LUFS))
        except ValueError as exc:
            raise RequestError(str(exc)) from exc

    paths = request.get("paths", [])
    if operation == "check_dependencies":
        if paths:
            raise RequestError("The dependency-check request must not include file paths.")
    elif not isinstance(paths, list) or not paths:
        raise RequestError(f"The {operation} request requires at least one file or folder.")
    if not isinstance(paths, list) or any(not isinstance(path, str) or not os.path.isabs(path) for path in paths):
        raise RequestError("Worker file paths must be absolute path strings.")

    output_dir = request.get("output_dir")
    if output_dir is not None and (not isinstance(output_dir, str) or not os.path.isabs(output_dir)):
        raise RequestError("output_dir must be null or an absolute path")

    cache = request.get("analysis_cache")
    if cache is not None:
        if operation not in {"analyze", "normalize"}:
            raise RequestError("analysis_cache is accepted only for audio operations")
        if not C.validate_analysis_cache_document(cache):
            raise RequestError("The worker analysis_cache field has an invalid structure.")
    roots = request.get("content_roots")
    if roots is not None:
        if not isinstance(roots, dict) or set(roots) != set(paths):
            raise RequestError("content_roots must map exactly the selected paths")
        for path, root in roots.items():
            if (not isinstance(root, str) or not os.path.isabs(root)
                    or os.path.commonpath([os.path.realpath(path), os.path.realpath(root)]) != os.path.realpath(root)
                    or os.path.realpath(root) == os.path.realpath(path)
                    or os.path.isdir(path)):
                raise RequestError("A selected file has an invalid source-folder mapping.")
    normalized_paths = [os.path.abspath(path) for path in paths]
    if roots is not None and len(set(normalized_paths)) != len(set(paths)):
        raise RequestError("The worker request contains duplicate file paths.")
    return {**request, "paths": normalized_paths,
            **({"content_roots": {os.path.abspath(path): root for path, root in roots.items()}}
               if roots is not None else {})}


def run(request: dict[str, Any]) -> int:
    request = _validate_request(request)
    operation = request["operation"]
    C.install_signal_handlers()
    tools = C.find_tools()
    if operation == "check_dependencies":
        _emit(operation, "result", ok=True)
        return 0

    paths = request["paths"]
    output_dir = request.get("output_dir")
    cache_document = request.get("analysis_cache")
    analysis_cache = cache_document["entries"] if cache_document else None

    def emit_progress(current, total, path, status):
        _emit(
            operation,
            "progress",
            current=current,
            total=total,
            file=os.path.basename(path),
            path=path,
            status=status,
        )

    def emit_file_done(row, current, total):
        columns = C.PREVIEW_COLUMNS if operation == "analyze" else C.REPORT_COLUMNS
        fields = {
            "current": current,
            "total": total,
            "row": {key: value for key, value in row.items() if key in columns},
        }
        if operation == "analyze" and row.get("_analysis_cache_entry"):
            fields["analysis_cache_entry"] = row["_analysis_cache_entry"]
        _emit(operation, "file_done", **fields)

    if operation == "analyze":
        rows, output_root = C.preview_paths(
            paths,
            tools,
            on_progress=emit_progress,
            on_result=emit_file_done,
            output_root=output_dir,
            analysis_cache=analysis_cache,
            content_roots=request.get("content_roots"),
            target_lufs=request.get("target_lufs", C.TARGET_LUFS),
        )
        C._check_cancelled()
        counts: dict[str, int] = {}
        for row in rows:
            counts[row["status"]] = counts.get(row["status"], 0) + 1
        _emit(
            operation,
            "result",
            output_path=output_root,
            summary=counts,
        )
        return 2 if counts.get("FAILED", 0) else 0

    rows, output_root = C.process_paths(
        paths,
        tools,
        on_progress=emit_progress,
        analysis_cache=analysis_cache,
        on_result=emit_file_done,
        output_root=output_dir,
        content_roots=request.get("content_roots"),
        target_lufs=request.get("target_lufs", C.TARGET_LUFS),
    )
    C._check_cancelled()
    try:
        os.makedirs(output_root, exist_ok=True)
    except OSError as exc:
        raise C._filesystem_tool_error("Could not create the report folder", exc, access="output") from exc
    stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S_%f")
    report_candidate = os.path.join(
        output_root, f"LUFSpot_report_{stamp}_{uuid.uuid4().hex[:8]}.csv"
    )
    report_path: str | None = report_candidate
    counts, summary = C.summarize(rows)
    report_error = None
    try:
        C.write_csv(report_candidate, rows)
    except C.ToolError as exc:
        report_path = None
        report_error = str(exc)
        summary += ". Could not save the report: " + report_error
    _emit(
        operation,
        "result",
        summary=summary,
        output_path=output_root,
        report_path=report_path,
        counts=counts,
        report_error=report_error,
    )
    return 2 if counts.get("FAILED", 0) else 0


def _main() -> int:
    """Return 0 on success, 2 for file failures, or 1 for a fatal request error."""
    operation = "unknown"
    try:
        request = _read_request(sys.stdin)
        candidate_operation = request.get("operation")
        if isinstance(candidate_operation, str):
            operation = candidate_operation
        return run(request)
    except (RequestError, C.ToolError) as exc:
        _emit(operation, "fatal_error", error=str(exc))
        return 1
    except Exception as exc:  # noqa: BLE001 - worker must terminate with one structured error
        print(f"worker failure: {exc}", file=sys.stderr)
        _emit(operation, "fatal_error", error=str(exc))
        return 1


def main() -> int:
    try:
        return _main()
    except C.CancelledError:
        C._finish_cancellation()
        return 1


if __name__ == "__main__":
    sys.exit(main())
