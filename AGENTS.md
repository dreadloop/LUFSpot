# LUFSpot Agent Guide

## Product invariants

- Replace an input file only with a fully verified candidate, in one atomic step, and
  only if the input is unchanged since analysis. On failure or cancellation, leave the
  input untouched.
- Keep no backup. Undo relies on the `MP3GAIN_UNDO` tag, so never replace a file unless a
  trial undo of the candidate restores the original audio.
- A replaced file gets a new modified date. Preserve its creation date, extended
  attributes, permissions and ACL. Refuse locked files, read-only files and files with
  more than one hard link. Replace a symlink's target, never the link.
- Restore Original follows the same replacement rules as normalizing.
- Never transcode. Only `mp3rgain` may change MP3 frame/global-gain data.
- Treat missing/inconclusive verification as failure and remove the candidate.
- Default to approximately -14 LUFS; custom targets range from -30 to -5 LUFS
  with up to one decimal place. Preserve the -1 dBTP boost peak ceiling.
  Do not add limiting, compression, or formats incidentally.
- Never rewrite already-normal or immutably peak-capped tracks.
- Playback only reads files. Apply gain live, by the exact MP3 step and never a rounded
  1.5 dB, so After sounds like the file that normalizing would produce. Before is always the
  file as it is now, never an undone earlier change. The track in the player is always a
  selected one. Analyzing keeps it playing; normalizing or restoring closes the player.

## Contracts

- `backend/lufspot_core.py` owns collection, analysis, gain selection,
  verification, atomic replacement, restoring, result summaries, and the analysis-cache
  schema.
- Pass the validated target explicitly per operation; never mutate a global
  target. Preview and result rows include `target_lufs`, which is empty when restoring.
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
  diagnostic-only. Protocol version 5 has the operations `check_dependencies`,
  `analyze`, `normalize` and `restore`. Analyze and normalize requests accept
  `target_lufs`, defaulting to -14 when omitted; restore rejects it. Rows carry the
  boolean `can_restore`. Measurements in the version 1 cache remain target-independent.
- Candidates live in a private `*.lufspot_tmp` folder beside the real file. Collection
  and imports skip those folders.
- Internal JSON status codes are stable. Translate them only at the UI edge.

## Commands

```sh
python3 -m pip install -e '.[dev]'   # install with dev extras
make check                           # ruff + mypy + fast tool-free tests
make test-integration                # needs ffmpeg + mp3rgain
make test-all                        # everything, including slow tests
make publish-check                   # complete local publication gate, no upload
clang -fsyntax-only -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -Werror app/main.m
clang -fsyntax-only -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -Werror -DLUFSPOT_BUNDLED_RUNTIME=1 app/main.m
bash app/build_app.sh
make build-release                   # self-contained arm64 app and source companion
make verify-release                  # relocated release runtime and safety smoke
make package-release                 # rebuild and verify versioned local downloads
git diff --check
```

`make check`, `make test-fast`, lint, typecheck, the `clang` line, and
`git diff --check` need no external audio tools. `.github/workflows/ci.yml`
runs for pull requests, `v*` version tags, and manual dispatch
(`gh workflow run CI`). `nightly.yml` runs it for `main` once a night if the
latest commit has not been tested. Pushes to `main` do not start it, so run the
checks locally too. It has a fast job for the oldest and newest supported Python
(3.10 and 3.14), an integration job that runs the full suite, and a macOS 26 job
that builds `LUFSpot.app` with Xcode 26.4.1. CI also runs
`git show --format= --check --diff-merges=first-parent HEAD` on the committed HEAD
and compiles both development and bundled-runtime launchers.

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

Never use a personal music file, in a test or in the app. LUFSpot replaces its
input and keeps no backup. For manual checks, use fresh copies of generated MP3s
and a scratch copy of the app with its own preferences, as in
[docs/images/CAPTURE.md](docs/images/CAPTURE.md#app).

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
- Call out changes to atomic replacement or restoring, verification checks, the
  analysis-cache schema, the worker protocol, status codes,
  preserved file attributes, the loudness target or peak ceiling, or macOS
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
