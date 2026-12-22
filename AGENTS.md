# LUFSpot Agent Guide

## Product invariants

- Never modify an input file.
- Never transcode. Only `mp3rgain` may change MP3 frame/global-gain data.
- Publish changed output only after every verification check passes.
- Treat missing/inconclusive verification as failure and remove the candidate.
- Default to approximately -14 LUFS; custom targets range from -30 to -5 LUFS
  with up to one decimal place. Preserve the -1 dBTP boost peak ceiling.
  Do not add limiting, compression, or formats incidentally.
- Already-normal or immutably peak-capped tracks produce no duplicate copy.

## Contracts

- `backend/lufspot_core.py` owns collection, analysis, gain selection,
  verification, transactional publication, result summaries, and the analysis-cache
  schema.
- Pass the validated target explicitly per operation; never mutate a global
  target. Preview and result rows include `target_lufs`.
- Cache documents are `{version: 1, entries: {...}}`. Each entry contains the
  canonical path, size, nanosecond mtime, SHA-256, complete analysis, and probe
  data. Never reuse it without revalidating the fingerprint.
- `backend/lufspot_worker.py`, the private worker, accepts one versioned JSON
  request on stdin and emits versioned JSON Lines on stdout. Each file
  emits `file_start` (with `path`) when work begins, then `progress` and
  `file_done` together when it finishes; `current` counts finished files only.
  Files run in parallel, so their events interleave. AppKit rejects a
  `file_start` for a path outside the request, for one already started or
  finished, and after the terminal event. Normal completion
  ends with exactly one `result` or `fatal_error`; signal cancellation cleans up
  and terminates by that signal without a terminal event. Stderr is
  diagnostic-only. AppKit must use returned `input_path`/`output_path` mappings
  rather than reconstructing destinations. Protocol version 4 audio requests accept `target_lufs`, defaulting
  to -14 when omitted. Measurements in the version 1 cache remain target-independent.
- Internal JSON status codes are stable. Translate them only at the UI edge.

## Commands

```sh
python3 -m pip install -e '.[dev]'   # install with dev extras
make check                           # ruff + mypy + fast tool-free tests
make test-integration                # needs ffmpeg + mp3rgain
make test-all                        # everything, including slow tests
make publish-check                   # complete local publication gate, no upload
clang -fsyntax-only -fobjc-arc -Wall -Wextra -Werror app/main.m
clang -fsyntax-only -fobjc-arc -Wall -Wextra -Werror -DLUFSPOT_BUNDLED_RUNTIME=1 app/main.m
bash app/build_app.sh
make build-release                   # self-contained arm64 app and source companion
make verify-release                  # relocated release runtime and safety smoke
make package-release                 # rebuild and verify versioned local downloads
git diff --check
```

`make check`, `make test-fast`, lint, typecheck, the `clang` line, and
`git diff --check` need no external audio tools. `.github/workflows/ci.yml`
runs only for `v*` version tags and manual dispatch (`gh workflow run CI`),
because macOS minutes count ten times against the private repository's Actions
allowance; run the checks locally for everyday changes. It has a fast job for
the oldest and newest supported Python (3.10 and 3.14), an integration job that
runs the full suite, and a macOS 26 job that builds `LUFSpot.app` with Xcode
26.4.1. CI also runs `git show --format= --check --diff-merges=first-parent HEAD`
on the committed HEAD and compiles both development and bundled-runtime launchers.

The self-contained release is separate from the development app. Its compiled
launcher uses only bundled Python, and release workers use only bundled audio
tools. Missing components must fail rather than search the host. Keep the
dependency URLs and SHA-256 pins in `app/release-dependencies.json`. Share the
matching source companion and preserve third-party licenses. Local ad-hoc
signing is not Developer ID signing or notarization. Build commands never upload.

## Testing

Fast tests must not require external audio tools. Mark tests using ffmpeg,
ffprobe, or mp3rgain as `integration`; mark expensive Hypothesis/stress coverage
as `slow`. Use generated synthetic MP3 fixtures in temporary directories and
include adversarial truncated, stale-cache, metadata, subprocess, and cleanup
cases for safety changes.

## Commit messages

- Use a concise imperative subject describing the concrete change, short enough
  to fit one line in `git log --oneline`. Follow the repository's existing
  plain-language style.
- Add a body for nontrivial behavior changes, race conditions, persistence
  changes, performance work, or changes spanning several concerns. Explain the
  problem, resulting behavior, and important rationale or constraints.
- A subject alone is sufficient when it fully explains a simple change. Scale
  detail to the reasoning required, not the number of files.
- Summarize meaningful secondary changes without listing every file or
  restating the diff. Use short paragraphs or bullets as appropriate.
- Call out changes to transactional publication, verification checks, the
  analysis-cache schema, the worker protocol, status codes,
  filename/destination behavior, the loudness target or peak ceiling, or macOS
  packaging and signing explicitly.

## Changelog

For a user-visible change, add one line under `## Unreleased` in `CHANGELOG.md` in
the same commit.

If a change alters anything shown in a README image (`docs/images/`), recapture that
image in the same change following [docs/images/CAPTURE.md](docs/images/CAPTURE.md),
or say in the handoff which image is now stale.

## Handoff

Before handoff, inspect the exact diff and confirm that tests/builds created no
tracked artifacts. Do not commit, tag, notarize, or publish unless explicitly
requested.

One-off audit and cross-agent review reports are local handoff artifacts. They
are git-ignored and must never be committed or linked as repository documentation.
Lasting rules belong in this guide, the README, relevant docs, and tests.
