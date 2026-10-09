# LUFSpot

LUFSpot is a native macOS utility that adjusts MP3 loudness without re-encoding.
Drop MP3 files or folders, review the planned lossless gain changes, and create
verified copies. Originals are never modified.

LUFSpot defaults to approximately **-14 LUFS**. The main-window **Target Volume**
control accepts **-30 to -5 LUFS**, with up to one decimal place, and remembers
the last valid target across launches. LUFSpot allows boosts only when the
measured result remains at or below **-1 dBTP**. The default target and peak
ceiling approximate [Spotify's Normal setting](https://support.spotify.com/us/artists/article/loudness-normalization/).
LUFSpot processes each file independently and does not control Spotify playback.
It also works with MP3s used in other players.

## Install

LUFSpot is currently built locally. The development build uses installed tools;
the self-contained build bundles its Python runtime and audio tools. Neither
build is Developer ID signed or notarized.

Build requirements are Python 3.10 or newer with pip, Homebrew, and Xcode Command
Line Tools. The self-contained release targets Apple Silicon and macOS 14 or newer.
The development app has a macOS 11 deployment target; the selected Python and
Homebrew packages must also support your macOS version. Older macOS versions
and Intel Macs have not been validated for distribution.
Setup installs ffmpeg, mp3rgain from its upstream `M-Igashi/tap` Homebrew tap,
and librsvg (used to build the application icon).

```sh
./setup.sh
```

The setup script installs ffmpeg/mp3rgain when missing, bundles the pinned
Mutagen metadata verifier, builds the native app, and ad-hoc signs it. This is a
development build. Ad-hoc signing does not provide Developer ID verification or
notarization for downloaded apps.

### Self-contained local build

On an Apple Silicon Mac with Python 3.10 or newer, Xcode tools, ffmpeg, and
librsvg installed, run:

```sh
make build-release
```

This downloads checksum-pinned dependencies, builds a small FFmpeg configuration,
collects license notices and corresponding source, ad-hoc signs the app, and
tests a relocated copy with generated MP3s. Downloads stay in the ignored
`build/release-downloads/` cache. A bad checksum or failed verification stops the
build without replacing the previous successful app.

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

Run `make verify-release` to repeat the relocation and safety smoke checks.
The developer's ffmpeg generates test fixtures; the app's bundled tools perform
all analysis, normalization, and output verification. This command does not
upload, notarize, or enroll an Apple account.

To rebuild and prepare the local download files, run:

```sh
make package-release
```

This creates `dist/release-<version>/` with `LUFSpot-<version>-macos-arm64.zip`,
the matching `LUFSpot-<version>-sources.tar.gz`, and `SHA256SUMS`. The version
comes from the app and must match `pyproject.toml`. Packaging checks that every
project file in the source companion matches the current build source. It then
extracts the ZIP with macOS tools, checks file contents, permissions and symlinks,
and runs the release verification on the extracted app and source companion.
Archive metadata uses fixed timestamps and contains no builder identity or
extended attributes. Packaging leaves the previous download directory intact
if verification fails. Generated downloads stay out of Git, and the command
does not upload them. Commit the reviewed source before sharing a release.

To repeat packaging of an existing build without rebuilding, use
`python3 -m app.package_release`. This refuses stale source companions.

## Use

1. Open `LUFSpot.app`.
2. Drop MP3 files or folders into the window, or choose **Add More...**.
3. Set **Target Volume** if desired; enter the magnitude or paste a signed value.
4. Select rows and choose **Analyze Selected** to review their measured loudness,
   true peak, and planned gain, or choose **Analyze All** to measure the whole list.
5. Choose **Normalize All** to create verified copies of all ready tracks, or
   select rows and choose **Normalize Selected** to process just their ready tracks.

Changing the target clears the old gain preview and requires analysis again
before either normalization action. Analyze Selected refreshes only the selected
tracks at the new target; other tracks remain unavailable until analyzed.
Invalid target entries show a validation message; Escape restores the last
committed target. Targets are approximate because MP3 gain
uses roughly 1.5 dB steps, and peak safety can cap boosts below the target.
CSV reports include the selected target as the third column, `target_lufs`.
Read columns by name rather than fixed positions when consuming reports.

Analyze Selected accepts every selected track, including failed and previously
normalized tracks. Analyze All includes the whole list regardless of the filter.
Each Selected button sits above its All button. An empty selection disables both
Selected actions. Command-R runs Analyze All; Return runs Normalize All.

Choose either analysis action again to refresh its tracks or retry failures.
Unchanged files reuse fingerprint-validated analysis; changed files are measured again.
The selection count shows how many selected tracks are ready. During a run it
shows only the live selected count. Both normalization
buttons accept only **Ready** and **Ready (peak-capped)** tracks. Normalize All
includes ready tracks hidden by the current filter. A mixed selection leaves
failed and no-copy tracks untouched.

After a batch finishes, remaining ready tracks can run without another Analyze.
Completed tracks stay out of later batches until analysis refreshes them.
Analysis also refreshes failed or interrupted tracks for another attempt.
At an unchanged target, selected analysis leaves other tracks and their current
previews unchanged.
Every batch reports only the tracks it processes and keeps the selected target.
Collection excludes inputs inside that run's output folder and duplicate file
identities. Such inputs remain unprocessed, appear in the completion notice,
and require Analyze before another normalization attempt. Reports include only
processed tracks; outputs and the report from a completed run remain accessible.

Adding or removing inputs invalidates the current preview and requires analysis
again before normalization. The selection count shows no ready tracks until
analysis refreshes the preview.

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
The 0.8 dB boundary is inclusive. For large adjustments, LUFSpot corrects
approximate step rounding if the exact MP3 multiplier would otherwise leave
the result outside that band. A source that needs more than the 30-step safety
cap can still need another pass; a peak-capped result cannot accept another
safe boost.

Notifications are off on fresh installs. Enabling them in Settings triggers the
standard macOS permission request.

Cancelling interrupts outstanding work and removes temporary candidates.
Completed analysis previews and outputs that passed verification remain valid;
the table shows which files completed. Unfinished tracks from that run require
analysis before retrying. LUFSpot retains cached source measurements and verifies
their fingerprints on the next analysis, so unchanged inputs do not need another
ffmpeg measurement. It clears unfinished gain plans and result fields while
preserving links to earlier published outputs. Untouched ready tracks can still
run immediately. Completed outputs remain accessible through **Open Output Folder**
and the row menu.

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

Every completed normalization attempts to write a collision-resistant CSV report.
Reports contain full input and output paths. Redact those paths before sharing
a report or a screenshot of file details.
Reports are published atomically after writing completes; a failed write leaves
no partial final report, and an existing file at the report path is never replaced.
Only published outputs have an `output_path` and post-processing measurements;
failed, skipped, and no-copy rows leave those fields empty. Failed or skipped
rows also leave `actual_mp3_gain_db` empty. No-copy rows record `+0.00`.
`actual_mp3_gain_db` retains the report convention of 1.5 dB per applied MP3
step. Gain selection and safety checks use the exact step of approximately
1.50515 dB. Columns:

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

The core is in `backend/lufspot_core.py`, the private app-worker bridge is in
`backend/lufspot_worker.py`, and the native AppKit application is in `app/main.m`.
Editable and wheel installs expose the modules under the `backend` namespace,
for example `import backend.lufspot_core`. This is an implicit namespace package;
an `__init__.py` is not required. The top-level `import lufspot_core` used by tests
and the bundled worker relies on their explicit local search-path setup, rather
than a top-level module exported by the install.

The worker protocol is an internal implementation detail; LUFSpot does not
provide or support a command-line interface.
See [AGENTS.md](AGENTS.md) for invariants and safe agentic-development guidance.
[Performance notes](docs/PERFORMANCE.md) describe the synthetic benchmark.
[sample_report.csv](sample_report.csv) shows a report with fictitious paths and
measurements. Real `LUFSpot_report_*.csv` files are local artifacts ignored by Git.
The development Mutagen dependency allows compatible updates; app builds pin the
version in `requirements-runtime.txt` and `app/release-dependencies.json`.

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

## License

LUFSpot's source is available under the [MIT license](LICENSE).
[Mutagen](https://mutagen.readthedocs.io/en/latest/) uses GPL-2.0-or-later.
The external audio tools retain their own licenses. LUFSpot's MIT license does
not replace dependency licenses; distributing a bundled app requires their
notices and any required corresponding source.
