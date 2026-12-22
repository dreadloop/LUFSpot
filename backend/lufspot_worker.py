#!/usr/bin/env python3
"""Private JSON-lines worker used only by the bundled LUFSpot AppKit app."""

from __future__ import annotations

import json
import os
import sys
from typing import Any, TextIO

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lufspot_core as C  # noqa: E402

PROTOCOL_VERSION = 5
OPERATIONS = {"check_dependencies", "analyze", "normalize", "restore"}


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
    allowed = {"protocol_version", "operation", "paths", "analysis_cache", "target_lufs"}
    unknown = set(request) - allowed
    if unknown:
        raise RequestError(f"Unknown worker request field: {sorted(unknown)[0]}")
    if request.get("protocol_version") != PROTOCOL_VERSION:
        raise RequestError("The app and worker use incompatible protocol versions. Rebuild or reinstall LUFSpot.")
    operation = request.get("operation")
    if operation not in OPERATIONS:
        raise RequestError("Unknown worker operation.")

    if "target_lufs" in request and operation not in {"analyze", "normalize"}:
        raise RequestError("target_lufs is accepted only for analyze and normalize")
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

    cache = request.get("analysis_cache")
    if cache is not None:
        if operation == "check_dependencies":
            raise RequestError("analysis_cache is accepted only for audio operations")
        if not C.validate_analysis_cache_document(cache):
            raise RequestError("The worker analysis_cache field has an invalid structure.")
    return {**request, "paths": [os.path.abspath(path) for path in paths]}


def run(request: dict[str, Any]) -> int:
    request = _validate_request(request)
    operation = request["operation"]
    C.install_signal_handlers()
    tools = C.find_tools()
    if operation == "check_dependencies":
        _emit(operation, "result", ok=True)
        return 0

    paths = request["paths"]
    cache_document = request.get("analysis_cache")
    analysis_cache = cache_document["entries"] if cache_document else None

    def emit_file_start(path):
        _emit(operation, "file_start", path=path)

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
        columns = C.PREVIEW_COLUMNS if operation == "analyze" else C.RESULT_COLUMNS
        fields = {
            "current": current,
            "total": total,
            "row": {key: value for key, value in row.items() if key in columns},
        }
        if operation == "analyze" and row.get("_analysis_cache_entry"):
            fields["analysis_cache_entry"] = row["_analysis_cache_entry"]
        _emit(operation, "file_done", **fields)

    callbacks: dict[str, Any] = {
        "on_start": emit_file_start, "on_progress": emit_progress, "on_result": emit_file_done,
        "analysis_cache": analysis_cache,
    }
    if operation == "restore":
        rows = C.restore_paths(paths, tools, **callbacks)
    else:
        batch = C.preview_paths if operation == "analyze" else C.process_paths
        rows = batch(paths, tools, target_lufs=request.get("target_lufs", C.TARGET_LUFS), **callbacks)
    C._check_cancelled()
    counts, summary = C.summarize(rows)
    _emit(operation, "result", summary=summary, counts=counts)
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
