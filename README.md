# LUFSpot

LUFSpot is a small native macOS utility for making MP3 Local Files feel closer
to Spotify's Normal playback level. Drop MP3 files or folders, review the safe
lossless gain changes, and create verified copies without re-encoding.

LUFSpot defaults to approximately **-14 LUFS**. The main-window **Target Volume**
control accepts **-30 to -5 LUFS**, with up to one decimal place, and remembers
the last valid target across launches. LUFSpot allows boosts only when the
measured result remains at or below **-1 dBTP**. The default target and peak
ceiling are practical Spotify-like values, not a guarantee of identical playback:
Spotify does not publish a stable Local Files normalization contract.

## Install

LUFSpot v1 is a locally built utility. It is not notarized or distributed with
a private Python runtime.

Requirements: macOS 11 or later, Homebrew, and Xcode Command Line Tools. Setup
installs ffmpeg, mp3rgain, and librsvg (used to build the application icon).

```sh
./setup.sh
```

The setup script installs ffmpeg/mp3rgain when missing, bundles the pinned
Mutagen metadata verifier, builds the native app, and ad-hoc signs it. If
Gatekeeper blocks the locally built app, right-click `LUFSpot.app` and choose
Open.

## Use

1. Open `LUFSpot.app`.
2. Drop MP3 files or folders into the window, or choose **Add More...**.
3. Set **Target Volume** if desired; enter the magnitude or paste a signed value.
4. Choose **Analyze** to review measured loudness, true peak, and planned gain.
5. Choose **Normalize** to create verified copies.

Changing the target clears the old gain preview and requires **Analyze** again
before **Normalize**. Invalid target entries show a validation message; Escape
restores the last committed target. Targets are approximate because MP3 gain
uses roughly 1.5 dB steps, and peak safety can cap boosts below the target.
CSV reports include the selected target as the third column, `target_lufs`.
Read columns by name rather than fixed positions when consuming reports.

Choose **Analyze** again to refresh the preview or retry failed files. Unchanged
files reuse fingerprint-validated analysis; changed files are measured again.
Right-click a row to reveal its input in Finder, or its last verified output,
whose menu label shows the target used to produce it. A target change does not
change or remove that earlier output. New imports are disabled during a run; an import
already being collected waits until that run finishes.

By default, output is written to `~/Desktop/Normalized Audio/` so every run has
one predictable destination. A custom parent folder or a per-run location
prompt can be selected in Settings.
Folder contents retain their relative layout, and collisions receive ` (2)`,
` (3)`, and so on. Publication never replaces an existing output, including
case-equivalent names and files created by another run. Existing output folders
are excluded when scanning inputs.
Normalizing the same unchanged source again, including at a different target,
creates a new numbered copy if gain is needed. The earlier copy is preserved;
the row's output link then points to the newest verified copy.

Tracks already within 0.8 dB of the target, or unable to accept one safe MP3
gain step, are not copied. The table labels these as **Already normal - no copy**
or **Already safe - no copy**. Originals are never modified.

Notifications are off on fresh installs. Enabling them in Settings triggers the
standard macOS permission request.

Cancelling interrupts outstanding work and removes temporary candidates.
Outputs that had already completed verification remain valid; the table shows
which files completed so the batch can be reviewed or run again. Completed
outputs remain accessible through **Open Output Folder** and the row menu.

## Audio policy and safety

- Integrated loudness is measured with ffmpeg's BS.1770 `loudnorm` analysis.
- True peak is independently estimated with 4x floating-point oversampling and
  `astats`, retaining peaks above 0 dBTP.
- MP3 gain is quantized in approximately 1.5 dB steps and applied by `mp3rgain`.
- Audio is decoded only for measurement and verification; it is never encoded.
- Attenuation uses the nearest step and verifies the expected peak reduction.
  Boost planning accounts for the exact MP3 step (about 1.505 dB) and measured
  boosted output must stay at or below -1 dBTP. No limiter, compressor, or
  transcoder is used.
- Changed audio remains a temporary candidate until codec, sample rate, bitrate,
  MP3 frame count, metadata/artwork, loudness shift, true peak, and full decoded
  signal correspondence all pass. An inconclusive check is a failure.
- Failed tool exits, decoding errors, and empty or non-finite decoded signals
  fail verification. Sample correspondence uses the exact MP3 multiplier with
  a small absolute and relative numerical tolerance.
- Metadata verification includes ID3 frames, unknown ID3 frame data, ID3v1,
  and APEv2 text/binary values. A gain tool that changes artwork metadata causes
  rejection of the candidate.
- Cancelling stops tool process groups before removing owned temporary files.
- Failed or cancelled candidates are deleted. Successfully verified candidates
  are atomically published into the output tree. Failed deletion is retried
  while the worker retains ownership. Startup never deletes files by filename
  suffix; a forced termination can leave temporary files for manual review.

Every completed normalization attempts to write a collision-resistant CSV report.
Reports are published atomically after writing completes; a failed write leaves
no partial final report. Columns:

`input_path`, `output_path`, `original_lufs`, `original_tp`, `ideal_gain_db`,
`peak_limited_max_gain_db`, `actual_mp3_gain_db`, `resulting_lufs`,
`resulting_tp`, `status`, `reason`, `warnings`.

Internal/report statuses are `READY`, `CAP_READY`, `CAP_NORMAL`, `NORMAL`,
`NORMALIZED`, `CAP_NORMALIZED`, `ALREADY_CAP_NORMAL`, `ALREADY_NORMAL`,
`FAILED`, `SKIPPED_NOT_MP3`, and `SKIPPED_NOT_FOUND`. The app translates these
into concise user-facing labels.

## Development

```sh
python3 -m pip install -e '.[dev]'
make check             # lint, types, fast tool-free tests
make test-integration  # real ffmpeg/mp3rgain tests
make test-all          # complete suite, including property/stress tests
bash app/build_app.sh  # build and validate LUFSpot.app
```

The core is in `backend/lufspot_core.py`, the private app-worker bridge is in
`backend/lufspot_worker.py`, and the native AppKit application is in `app/main.m`.
Editable and wheel installs expose the modules under the `backend` namespace,
for example `import backend.lufspot_core`. This is an implicit namespace package;
an `__init__.py` is not required. The top-level `import lufspot_core` used by tests
and the bundled worker relies on their explicit local search-path setup, rather
than a top-level module exported by the install.

The worker protocol is an internal implementation detail; LUFSpot does not
provide or support a command-line interface.
See `AGENTS.md` for invariants and safe agentic-development guidance.

## Limitations

- MP3 only. Other formats are reported as skipped.
- Lossless MP3 global gain is coarse, so exact -14.00 LUFS results are neither
  possible nor desirable if they require re-encoding.
- LUFSpot normalizes each track independently; it does not preserve album-wide
  loudness relationships.
- Already-clipped source audio is not repaired.
- v1 is intended for local building, not public binary redistribution. A public
  release would additionally require Developer ID signing, notarization, and a
  supported runtime/installer lifecycle.

LUFSpot stores settings in macOS user defaults and writes only the outputs and
reports the user requests. It has no analytics or network service; setup/build
may access package repositories to install declared dependencies.
