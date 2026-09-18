# Audit verification and remediation

The supplied audit was checked against the repository and exercised with temporary
synthetic fixtures. Its ten listed concerns were substantiated, with an important
distinction: missing metadata verification was initially a coverage gap, not proof
that every normalization lost metadata. No audio-policy change was needed.

| Finding | Independent verification and resolution |
| --- | --- |
| Startup suffix-based deletion | Confirmed that the recursive sweep could delete matching directories and another worker's candidates. Removed the sweep and its obsolete UI/settings state. Cleanup now relies on the worker's owned-file registry. Forced termination can leave temporary files; startup does not guess ownership. |
| Fingerprinting after analysis | Confirmed that new bytes could receive old measurements. Fingerprint reads now check file identity/stat stability; analysis is bracketed by fingerprints, and the cache retains the measured fingerprint. Changed inputs also fail before normalized output is published. |
| Ownership lost after failed deletion | Confirmed unconditional unregistering in the inner gain temporary. Failed deletion now preserves ownership and the original error; normal worker exit retries owned-file cleanup. |
| Incomplete metadata verification | Added APEv2 text/binary values, raw ID3v1, and unknown ID3 frame data to existing ID3 checks. A missing verifier fails closed. Known gain bookkeeping tags retain their existing exemptions. |
| Canonical/lexical content-root mismatch | Reproduced with a symlink alias of a content root. Explicit roots now use canonical paths for both validation and relative destination construction; existing output symlinks leading outside the output root are rejected. |
| Editable installation | Reproduced Hatchling's package-selection error in a fresh virtual environment. Explicitly selecting `backend` fixes editable installation and installed module imports. |
| Unbounded native probes / undrained pipes | Replaced synchronous UI-thread discovery with background discovery and bounded probes that drain both streams and cap output. Cancelling during discovery invalidates the pending launch. Native tests exercise pipe pressure, hangs, excessive output, and late-launch cancellation. |
| Notification thread/path handling | Notification handling now dispatches to the main queue. Notification paths come from structured worker results, including filenames containing newlines. Native regressions cover both behaviors. |
| Partial CSV reports | Reports are written, flushed, and synced in an owned sibling temporary before atomic replacement. An injected disk-full failure preserves the previous report and removes the temporary. |
| Overstated test coverage | Explicit integration markers no longer receive the unit marker. Both legacy parallel comparisons now use four workers; cleanup tests inspect actual randomized temporary names. Stress tests are marked slow, successful synthetic batches must not contain failures, and a redundant existence-only re-encoding test was removed (a real re-encoding regression already exists). |

## Runtime findings

With `mp3rgain` 3.8.0, a generated MP3 containing APEv2 binary artwork retained
the artwork bytes but its item type changed from binary to text. The new metadata
check rejects that candidate and leaves the source untouched. A generated file
with APE text and ID3v1 tags passes. The integration test permits success only
when metadata is preserved, so a future gain-tool version that preserves binary
items can pass without weakening verification.

The full suite also exposed a pre-existing property-test modeling error: simulated
gain used the rounded 1.5 dB display value while peak planning uses the actual
MP3 multiplier (about 1.50515 dB). The test now uses `EXACT_STEP_DB`, with the
failing example retained. The gain-selection algorithm was not changed.

The full run also exposed a subprocess-cleanup issue on this macOS environment:
signaling a process group could return a permission error after its child had
exited, leaving the child registered. Cleanup now reaps/checks the child before
accepting this condition; denial for a still-running child still raises. The
truncated-MP3 reproduction and both denial cases are covered.

## Validation scope

Baseline `make check` passed; baseline editable installation failed with
Hatchling's "Unable to determine which files to ship" error. Verification uses
macOS arm64, Python 3.14.7, ffmpeg/ffprobe 9.0.1, and mp3rgain 3.8.0. Development
Mutagen is 1.48.1; the application bundles its pinned 1.47.0 dependency.

Completed validation:

- Editable installation in a fresh virtual environment; installed module imports
  and `pip check` pass.
- `make check` passes, including lint, typing, and native behavioral regressions.
- `make test-integration` passes.
- `make test-all` passes: 207 tests in 129.68 seconds. The subsequently corrected
  parallel property test is checked separately.
- `clang -fsyntax-only -fobjc-arc app/main.m` passes.
- `bash app/build_app.sh` passes in an isolated copy, including signature
  verification. The icon compiler used its existing actool fallback.
- The audit regressions pass with the bundled Mutagen 1.47.0 dependency.
- `git diff --check` passes; tests/builds created no tracked artifacts.

Native checks exercise AppDelegate behavior without opening the user's existing
app or sending real notifications. Builds run from a temporary copy, preserving
the existing `LUFSpot.app`. Tests use generated audio only. No personal audio,
commit, tag, notarization, or publication is involved.

This work verifies the supplied findings and their regressions. It does not claim
exhaustive coverage of every historical MP3 tag format, every filesystem, or
notification delivery through macOS itself. Fingerprint checks detect ordinary
concurrent edits; they do not lock external editors or make an adversarially
changing filesystem immutable.

## Follow-up verification

- Confirmed that the native probe discarded `fatal_error` JSON when the worker
  exited nonzero. Completed probes now retain stdout independently of exit
  status. Python discovery and successful dependency results still require a
  normal zero exit; valid fatal events retain their specific diagnostic.
- Confirmed that the failure path previously returned immediately after
  `SIGKILL`. Added up to one second of termination polling so NSTask can reap the
  child. Native timeout/output-limit regressions check that the process has
  stopped and `waitpid` reports no remaining child. A persistent zombie leak was
  not established; the change closes the immediate-return cleanup gap without
  adding an unbounded wait.
- Repeated `pip install -e '.[dev]'` in a fresh virtual environment, then built a
  wheel and installed it in a second fresh environment. From a directory outside
  the repository, with Python isolated mode, both support
  `import backend.lufspot_core`; the wheel resolves it from `site-packages/backend`.
  Both environments pass `pip check`. A top-level installed `lufspot_core` is not
  required, so no force-include mapping or package-layout change was made. The
  import contract is now documented in the README.
- Left the fingerprint checks and CSV exception scope unchanged. No measured
  hashing bottleneck was established here; the production report caller passes
  a list, and arbitrary generator/programming exceptions need not be treated as
  filesystem report failures.

Follow-up validation passed: `make check` in the fresh editable environment,
native probe regressions (compiled with warnings as errors), Objective-C syntax
checking, the isolated app build, both installation checks, and
`git diff --check`. The existing app bundle and earlier uncommitted changes were
preserved; no tracked build artifacts were created.
