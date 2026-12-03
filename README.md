# LUFSpot

LUFSpot adjusts MP3 loudness on macOS without re-encoding. Drop files or folders, review
the planned gain changes, and create verified copies. Originals stay unchanged.

LUFSpot defaults to approximately **-14 LUFS**. **Target loudness** accepts **-30 to -5
LUFS** with up to one decimal place and remembers the last valid value. Boosted output
must measure at or below **-1 dBTP**. These defaults approximate [Spotify's Normal
setting](https://support.spotify.com/us/artists/article/loudness-normalization/).
LUFSpot adjusts each MP3 independently and does not control Spotify playback. The
resulting files also work in other players.

<img src="docs/images/analyzed.png" width="900" alt="LUFSpot after analysis, listing each MP3 with its loudness, true peak, planned gain, and status">

## Install

LUFSpot is currently built locally. The development build uses installed tools;
the self-contained build bundles its Python runtime and audio tools. Neither
build is Developer ID signed or notarized.

The development build needs Python 3.10 or newer with pip, Homebrew, and Xcode 26 or newer
(selected with `xcode-select`). Setup installs ffmpeg and mp3rgain from `M-Igashi/tap`. The app targets
macOS 14, but your Python and Homebrew packages must also support
your macOS version. The self-contained build targets Apple Silicon and macOS 14 or
newer. Older macOS versions and Intel Macs have not been validated for distribution.

```sh
./setup.sh
```

Setup installs missing tools, bundles the pinned Mutagen metadata verifier, builds
`LUFSpot.app`, and ad-hoc signs it. This development build is not Developer ID signed or
notarized.

### Self-contained local build

On an Apple Silicon Mac with Python 3.10 or newer, Xcode 26 or newer, and ffmpeg
installed, run:

```sh
make build-release
```

This downloads dependencies with pinned checksums, builds the MP3 analysis tools,
collects licenses and source, ad-hoc signs the app, and verifies a relocated copy with
generated MP3s. Downloads stay in the ignored `build/release-downloads/` cache. A
checksum or verification failure leaves the previous successful app intact.

The outputs are `dist/LUFSpot.app` and `dist/LUFSpot-sources.tar.gz`.
Make the matching source available when sharing the app. The generated archive
can be a separate download; recipients do not have to download it. Keep it out
of Git. LUFSpot's original source retains its MIT license; the combined
LUFSpot/Mutagen program uses GPLv3 terms.
The app includes dependency license texts in `Contents/Resources/Licenses/`.

The release app uses only bundled Python and audio tools. It requires no
Homebrew or Python installation on the recipient's Mac. It targets Apple
Silicon and macOS 14 or later; compatibility on macOS 14 still needs a clean-Mac
test before public distribution. Intel builds are not provided.

Run `make verify-release` to repeat the relocation and safety checks. Your installed
ffmpeg generates test fixtures; the app's bundled tools analyze, normalize, and verify
them. The command runs locally and does not upload or notarize the app.

To rebuild and prepare the local download files, run:

```sh
make package-release
```

`make package-release` creates `dist/release-<version>/` with
`LUFSpot-<version>-macos-arm64.zip`, `LUFSpot-<version>-sources.tar.gz`, and
`SHA256SUMS`. The app version must match `pyproject.toml`. Packaging checks the source
companion against the current source, extracts the ZIP, compares contents, permissions,
and symlinks, and verifies the extracted app. Archive headers use fixed timestamps, omit
builder identity, and store no extended attributes. A verification failure preserves the
previous download directory. Generated downloads stay out of Git. The command does not
upload them. Before packaging a new version, set it in `pyproject.toml` and move the
`Unreleased` changelog entries under it. Commit the reviewed source before sharing a
release.

Before tagging, compare the README images with the release build and recapture any that
no longer match, following the [capture notes](docs/images/CAPTURE.md).

To repeat packaging of an existing build without rebuilding, use
`python3 -m app.package_release`. This refuses stale source companions.

The icon source is `app/AppIcon.icon`, editable in Icon Composer. Its artwork has
an opaque, full-bleed background; macOS supplies the icon shape and edge treatment.
The build compiles both `Assets.car` and a legacy `AppIcon.icns` with Xcode's asset
compiler. Keep both resources in the bundle.

## Use

1. Open `LUFSpot.app`.
2. Drop MP3 files or folders into the window, or choose **Add Files…** (the **+** button).
3. Set **Target loudness** if needed. Enter `14` or `-14` for a target of -14 LUFS.
4. Select rows and choose **Analyze Selected** to review their measured loudness,
   true peak, and planned gain, or choose **Analyze All** to measure the whole list.
5. Choose **Normalize All** to create verified copies of every ready track, or
   **Normalize Selected** to copy only the ready tracks in your selection.

![Analyzing twelve MP3s, then normalizing the eleven that need a copy](docs/images/analyze-and-normalize.gif)

Changing the target clears planned gains. Analyze tracks again before normalizing.
**Analyze Selected** refreshes only the selected tracks; other tracks need analysis at
the new target too. Invalid entries show a validation message. Escape restores the last
saved target. MP3 gain uses roughly 1.5 dB steps, and the peak ceiling can prevent a
track from reaching the target. CSV reports record the target in `target_lufs`. Read
columns by name rather than position.

**Analyze Selected** analyzes all selected tracks, including failed and previously
normalized tracks. **Analyze All** analyzes the whole list, including tracks hidden by
the filter. Selected actions require a selection. Command-R runs **Analyze All**; Return
runs **Normalize All**; Command-period cancels a run. The File menu lists every action.

Analyze tracks again to refresh their plans or retry failures. Unchanged files reuse
verified cached measurements; changed files are measured again. The selection count
includes the number of ready tracks, except during a run. **Normalize All** and
**Normalize Selected** process only **Ready** and **Ready (peak-limited)** tracks.
**Normalize All** includes ready tracks hidden by the filter. Failed tracks and tracks
that need no copy stay unchanged.

After a batch, ready tracks that were not processed can run immediately. Analyze
completed, failed, or interrupted tracks before processing them again. At the same
target, **Analyze Selected** preserves other tracks' plans. Each batch reports only the
tracks it processes. Inputs inside that run's output folder and duplicate files are
excluded. The completion notice identifies unprocessed inputs; analyze them before
retrying. Completed outputs and reports remain accessible.

Adding or removing inputs clears planned gains. Analyze the list again before
normalizing.

Right-click a row to select it, analyze, normalize, or remove the selection, or reveal
its input or last verified output in Finder. The output menu label shows the target used
for that copy. The Status column widens to fit every reason; scroll the list sideways or
hover over a status to read it in full. Changing the target preserves the earlier
output. Imports are disabled during a run. Any import already in progress is added when
the run finishes.

Outputs go to `~/Desktop/LUFSpot Normalized Audio/` by default. In Settings, choose
another parent folder or ask for a location before each run. LUFSpot preserves imported
folder layouts and adds ` (2)`, ` (3)`, and so on to conflicting names. It never
replaces an existing output, including a name that differs only by letter case. Input
scans exclude the configured output folder. Processing the same source again creates
another numbered copy if gain is needed, even at a different target. The row links to
the newest verified copy.

Tracks within 0.8 dB of the target are not copied. Tracks that need a boost but cannot
accept one safe MP3 gain step are not copied either. The table distinguishes tracks near
the target from tracks blocked by the peak ceiling. Originals stay unchanged. The 0.8 dB
threshold includes its boundary. Large gain changes use the exact MP3 multiplier to
correct step rounding. The 30-step limit can leave a track short of the target; the peak
ceiling can also prevent a further boost.

Notifications are off on fresh installs. Enabling them in Settings triggers the
standard macOS permission request.

Cancelling stops unfinished work and attempts to remove temporary output files.
Completed analysis and verified outputs remain available. Analyze unfinished tracks
before retrying. Unchanged inputs can reuse cached measurements after validation. Ready
tracks outside the cancelled run can still normalize immediately. Earlier outputs remain
available through Open Output Folder and the row menu. A failed deletion or forced
termination can leave temporary files behind.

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
  and APEv2 text/binary values. It compares complete ID3 frame payloads, including
  artwork MIME/type and synchronized-lyrics fields. A gain tool that changes
  artwork metadata causes rejection of the candidate.
- Cancelling stops tool process groups before removing owned temporary files.
- Failed or cancelled candidates are deleted. Successfully verified candidates
  are atomically published into the output tree. Failed deletion is retried
  while the worker retains ownership. Startup never deletes files by filename
  suffix; a forced termination can leave temporary files for manual review.

Each completed normalization attempts to write a CSV report with a unique name. Reports
contain full input and output paths; redact them before sharing reports or screenshots
of file details. Reports appear only after writing finishes and never replace an
existing report. Only published outputs have `output_path` and result measurements.
Failed, skipped, and unchanged rows leave these fields empty. Failed and skipped rows
leave `actual_mp3_gain_db` empty; unchanged rows record `+0.00`. That field uses the
established reporting convention of 1.5 dB per MP3 step. Gain selection and safety
checks use the exact step of approximately 1.50515 dB. Columns:

`input_path`, `output_path`, `target_lufs`, `original_lufs`, `original_tp`, `ideal_gain_db`,
`peak_limited_max_gain_db`, `actual_mp3_gain_db`, `resulting_lufs`,
`resulting_tp`, `status`, `reason`, `warnings`.

Internal/report statuses are `READY`, `CAP_READY`, `CAP_NORMAL`, `NORMAL`,
`NORMALIZED`, `CAP_NORMALIZED`, `ALREADY_CAP_NORMAL`, `ALREADY_NORMAL`,
`FAILED`, `SKIPPED_NOT_MP3`, and `SKIPPED_NOT_FOUND`. The app translates these
into concise user-facing labels.

## Development

```sh
python3 -m venv .venv
source .venv/bin/activate
python3 -m pip install -e '.[dev]'
make check             # lint, types, fast tool-free tests
make test-integration  # real ffmpeg/mp3rgain tests
make test-all          # complete suite, including property/stress tests
bash app/build_app.sh  # build and validate LUFSpot.app
```

The core is in `backend/lufspot_core.py`, the worker is in `backend/lufspot_worker.py`,
and the AppKit app is in `app/main.m`. Editable and wheel installs expose
`backend.lufspot_core` and `backend.lufspot_worker` through an implicit namespace
package. Tests and the bundled worker configure their own search paths for `import
lufspot_core`; installed code should use `import backend.lufspot_core`.

LUFSpot supports its macOS app, not a normalization command-line interface. The worker
protocol is private. [AGENTS.md](AGENTS.md) records project rules. The
[changelog](CHANGELOG.md) lists user-visible changes. [Performance
notes](docs/PERFORMANCE.md) describe the synthetic benchmark.
[sample_report.csv](sample_report.csv) uses fictitious paths and measurements; real
`LUFSpot_report_*.csv` files stay out of Git. Development installs allow compatible
Mutagen updates. App builds pin its version in `requirements-runtime.txt` and
`app/release-dependencies.json`.

## Limitations

- MP3 only. The app ignores other formats when importing files.
- MP3 gain changes in roughly 1.5 dB steps, so tracks may finish above or below the
  selected target. LUFSpot never re-encodes to reach an exact value.
- LUFSpot normalizes each track independently; it does not preserve album-wide
  loudness relationships.
- Already-clipped source audio is not repaired.
- Public binary distribution is not yet supported. The release process still needs a
  signing, notarization, and installation plan.

LUFSpot remembers the main window's size and position between launches and keeps it
visible if the display arrangement changes. It stores settings in macOS user defaults.
Its analysis cache stays in memory for the current session. Processing writes temporary
files and saves requested outputs and reports. The app has no analytics or network
service. Setup and build commands may contact package repositories for declared
dependencies.

## AI-assisted development

AI coding tools helped write and review this project's code, tests, and
documentation. dreadloop directs the work and is responsible for the result.

## License

LUFSpot's source is available under the [MIT license](LICENSE).
[Mutagen](https://mutagen.readthedocs.io/en/latest/) uses GPL-2.0-or-later.
The external audio tools retain their own licenses. LUFSpot's MIT license does
not replace dependency licenses; distributing a bundled app requires their
notices and any required corresponding source.
