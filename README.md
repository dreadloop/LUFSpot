<p align="center">
  <img src="docs/images/icon.png" width="112" alt="">
</p>

<h1 align="center">LUFSpot</h1>

<p align="center">Balance the volume of your MP3s without re-encoding.</p>

LUFSpot is a Mac app that turns quiet MP3s up and loud ones down. Drop in files or
folders, review the planned changes, listen to them, and normalize. **Normalizing replaces
your original files** after their new versions pass verification. LUFSpot keeps no backup
copies, but **Restore Original** can undo the change.

<img src="docs/images/analyzed.png" width="900" alt="LUFSpot after analysis, listing each MP3 with its loudness, true peak, planned gain, and status">

LUFSpot defaults to approximately **-14 LUFS**. **Target loudness** accepts **-30 to -5
LUFS** with up to one decimal place and remembers the last valid value. Boosted output
must measure at or below **-1 dBTP**. These defaults approximate [Spotify's Normal
setting](https://support.spotify.com/us/artists/article/loudness-normalization/).
LUFSpot adjusts each MP3 independently and does not control Spotify playback. The
resulting files also work in other players.

## Install

The download needs an Apple Silicon Mac with macOS 14 or newer. It includes Python and
the audio tools, so there is nothing else to install. It has not been tested on macOS 14.

To install with [Homebrew](https://brew.sh), run this command, then continue with step 3:

```sh
brew install --cask dreadloop/tap/lufspot
```

To install without Homebrew, start with step 1.

1. Download `LUFSpot-<version>-macos-arm64.zip` and `SHA256SUMS` from the
   [latest release](https://github.com/dreadloop/LUFSpot/releases/latest) into the same
   folder. To verify the download, run this in that folder:

   ```sh
   shasum -a 256 --ignore-missing -c SHA256SUMS
   ```

2. Double-click the ZIP, then move `LUFSpot.app` to Applications and open it.
3. If macOS blocks the first launch and you trust the download, use **System Settings →
   Privacy & Security → Open Anyway**. See [Apple's
   instructions](https://support.apple.com/en-us/102445). The app is ad-hoc signed,
   without a Developer ID certificate or notarization.

LUFSpot replaces your MP3s and keeps no backup. Try it on copies first.

## Build from source

The development build needs Python 3.10 or newer with pip, Homebrew, and Xcode 26 or newer
(selected with `xcode-select`). Setup installs ffmpeg and mp3rgain from `M-Igashi/tap`. The app targets
macOS 14, but your Python and Homebrew packages must also support
your macOS version. Intel Macs have not been tested.

```sh
./setup.sh
```

Setup installs missing tools, bundles the pinned Mutagen metadata verifier, builds
`LUFSpot.app`, and ad-hoc signs it.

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
Homebrew or Python installation on the recipient's Mac. Intel builds are not provided.

Run `make verify-release` to repeat the relocation and safety checks. Your installed
ffmpeg generates test fixtures; the app's bundled tools analyze, normalize, verify, and
restore them. The command runs locally and does not upload or notarize the app.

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

Right after publishing a release on GitHub, start the Homebrew tap's update:

```sh
gh workflow run update-casks.yml --repo dreadloop/homebrew-tap
```

It updates the cask, audits it, test-installs the app, and pushes the change to the
tap. Confirm that the run succeeds. The tap also checks for new releases once a day, so
a missed step delays the Homebrew update instead of losing it.

To repeat packaging of an existing build without rebuilding, use
`python3 -m app.package_release`. This refuses stale source companions.

The icon source is `app/AppIcon.icon`, editable in Icon Composer. Its layers are flat SVG
shapes, with colors for the default, dark, clear, and tinted appearances in `icon.json`.
macOS supplies the icon shape, glass edges, and shadows.
The build compiles both `Assets.car` and a legacy `AppIcon.icns` with Xcode's asset
compiler. Keep both resources in the bundle.

## Use

1. Open `LUFSpot.app`.
2. Drop MP3 files or folders into the window, or choose **Add Files…** (the **+** button).
3. Set **Target loudness** if needed. Enter `14` or `-14` for a target of -14 LUFS.
4. Select rows and choose **Analyze Selected** to review their measured loudness,
   true peak, and planned gain, or choose **Analyze All** to measure the whole list.
5. To hear a change before you make it, select a track and press Space. See
   [Listen before you normalize](#listen-before-you-normalize).
6. Choose **Normalize All** to replace every ready track with its normalized version, or
   **Normalize Selected** to replace only the ready tracks in your selection. There is
   no confirmation step.
7. To undo a change, select the track and choose **Restore Original** from the File menu
   or the right-click menu.

![Analyzing twelve MP3s, then normalizing the eleven that need a gain change](docs/images/analyze-and-normalize.gif)

Changing the target clears planned gains. Analyze tracks again before normalizing.
**Analyze Selected** refreshes only the selected tracks; other tracks need analysis at
the new target too. Invalid entries show a validation message. Escape restores the last
saved target. MP3 gain uses roughly 1.5 dB steps, and the peak ceiling can prevent a
track from reaching the target.

**Analyze Selected** analyzes all selected tracks, including failed and previously
normalized tracks. **Analyze All** analyzes the whole list, including tracks hidden by
the filter. Selected actions require a selection. Command-R runs **Analyze All**; Return
runs **Normalize All**; Command-period cancels a run. The File menu lists every action.

Analyze tracks again to refresh their plans or retry failures. Unchanged files reuse
verified cached measurements; changed files are measured again. The selection count
includes the number of ready tracks, except during a run. **Normalize All** and
**Normalize Selected** process only **Ready** and **Ready (peak-limited)** tracks.
**Normalize All** includes ready tracks hidden by the filter. Failed tracks and tracks
that need no gain change are not modified.

After a batch, ready tracks that were not processed can run immediately. Analyze
completed, failed, or interrupted tracks before processing them again. At the same
target, **Analyze Selected** preserves other tracks' plans. Each batch summary covers only
the tracks it processes. Duplicate files are excluded. The completion notice identifies
unprocessed inputs; analyze them before normalizing again.

Adding or removing tracks keeps the plans of the tracks that stay in the list, and ready
tracks can still be normalized. Added tracks show **Needs analysis**, and **Normalize All**
skips them. A track that you remove and add again also needs analysis. If a file changes on
disk after analysis, LUFSpot measures it again when you normalize and uses a new gain, not
the planned one.

Right-click a row to select it, then analyze, normalize, restore, or remove the
selection, or reveal the file in Finder. The Status column widens to fit every reason;
scroll the list sideways or hover over a status to read it in full. Imports are disabled
during a run. Any import already in progress is added when the run finishes.

### Listen before you normalize

Select a track and press Space or click the play button below the list to play it from the
beginning. You can also double-click the track. Press the Right Arrow key or choose
**After** to hear it at the planned gain. Press the Left Arrow key or choose **Before**
to hear it as it is. The track keeps its place when you switch. Click the waveform to go
to another part. Space pauses, and Escape closes the player.

Playing never changes the file. LUFSpot applies the gain while it plays, by the same
amount that normalizing would. **Before** and **After** are dimmed when there is no
change to hear: the track needs analysis, or normalizing won't change it. Click them to
see which.

Analyzing keeps the track playing, and the window title shows the progress. **After**
becomes available when the track is ready. Normalizing or restoring stops playback, and
so does selecting a different track. If the sound output changes, for example when you
unplug headphones, playback pauses.

### What happens to your files

LUFSpot builds and verifies the new version in a temporary folder beside the original,
then swaps it in with one atomic rename. If a check fails, the file changes while
LUFSpot is working on it, or you cancel, the original stays as it was.

- A replaced file gets a new modified date. It keeps its name, creation date, Finder
  tags, other extended attributes, permissions, and access control list.
- A symbolic link stays in place. LUFSpot replaces the file it points to.
- LUFSpot refuses locked and read-only files, and files with more than one hard link. The
  Status column gives the reason.
- LUFSpot also refuses a file whose APE tag is at its start instead of its end.
- LUFSpot does not replace a file unless the gain change recorded in it can be undone.

### Restore Original

Each normalized file records its gain change in an `MP3GAIN_UNDO` tag. **Restore
Original** reads that tag, undoes the change, verifies the result, and replaces the file
under the same rules. One restore undoes every change recorded in the tag, including
repeated normalizations and changes made by other MP3 gain tools before LUFSpot. It
needs no analysis first and ignores the target.

The command is unavailable when analysis finds nothing to undo. If another program
removes the tag, LUFSpot cannot restore the file. It also cannot restore a file that is
too loud or too quiet to measure, and leaves that file unchanged. Analyze a restored track before
normalizing it again.

### When a track is not changed

Tracks within 0.8 dB of the target are not modified. Tracks that need a boost but cannot
accept one safe MP3 gain step are not modified either. The table distinguishes tracks near
the target from tracks blocked by the peak ceiling. The 0.8 dB
threshold includes its boundary. Large gain changes use the exact MP3 multiplier to
correct step rounding. The 30-step limit can leave a track short of the target; the peak
ceiling can also prevent a further boost.

### Progress, notifications, and cancelling

During a run, a bar on the Dock icon shows the same progress as the window. Runs shorter than
a second do not show it. The icon returns to normal when the run finishes, fails, or is
cancelled.

Notifications are off on fresh installs. Enabling them in Settings triggers the
standard macOS permission request.

Cancelling stops unfinished work and attempts to remove temporary files. Tracks that
finished before the cancel stay normalized or restored, and unfinished ones are not
changed. Completed analysis remains available. Analyze unfinished tracks before
retrying. Unchanged inputs can reuse cached measurements after validation. Ready tracks
outside the cancelled run can still normalize immediately. A failed deletion or forced
termination can leave a hidden folder ending in `.lufspot_tmp` beside the original. It is
safe to delete when LUFSpot is not running. Imports skip these folders.

## Audio policy and safety

- Integrated loudness is measured with ffmpeg's BS.1770 `ebur128` filter
  after resampling to 48 kHz, for both the source and the result.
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
- Before replacing a file, LUFSpot undoes the change on a second temporary file and
  confirms that the original audio comes back. It then writes the candidate to disk and
  checks the original's size, modified date, and SHA-256 hash again.
- Failed tool exits, decoding errors, and empty or non-finite decoded signals
  fail verification. Sample correspondence uses the exact MP3 multiplier with
  a small absolute and relative numerical tolerance. The undo check above rules out
  re-encoding, so this tolerance allows for decoder rounding on loud audio.
  The macOS Accelerate framework checks every sample.
- Restore Original compares exactly. It applies the undone change again to the
  restored version and requires the current file's decoded audio back.
- Metadata verification includes ID3 frames, unknown ID3 frame data, ID3v1,
  and APEv2 text/binary values. It compares complete ID3 frame payloads, including
  artwork MIME/type and synchronized-lyrics fields. A gain tool that changes
  artwork metadata causes rejection of the candidate.
- Existing ReplayGain track and album values in ID3 and APEv2 tags change by the exact
  gain applied, so ReplayGain players keep the same playback level. The reference
  loudness stays the same, and no ReplayGain tags are added. Verification checks each
  value. Values that cannot be read stay unchanged and add a warning to the track.
- When it changes ReplayGain values in ID3, LUFSpot records the total in a
  `LUFSPOT_REPLAYGAIN` tag. Other gain tools, and LUFSpot 1.1 and earlier, often leave
  those values alone, so Restore Original reverses only the recorded part and then removes
  the tag. If the values show that `mp3rgain` itself adjusted them, Restore Original
  reverses the whole change. It always does so for APEv2, which MP3Gain and newer
  versions of `mp3rgain` keep in step.
- Cancelling stops tool process groups before removing owned temporary files.
- Failed or cancelled candidates are deleted. A verified candidate replaces the
  original in one atomic rename. Startup never deletes files by filename suffix.

The Gain column uses the established convention of 1.5 dB per MP3 step. Gain selection
and safety checks use the exact step of approximately 1.50515 dB.

Internal statuses are `READY`, `CAP_READY`, `CAP_NORMAL`, `NORMAL`,
`NORMALIZED`, `CAP_NORMALIZED`, `ALREADY_CAP_NORMAL`, `ALREADY_NORMAL`,
`RESTORED`, `FAILED`, `SKIPPED_NOT_MP3`, and `SKIPPED_NOT_FOUND`. The app translates these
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
protocol is private. See [CONTRIBUTING.md](CONTRIBUTING.md) before you open an issue or
pull request, and report security problems as described in [SECURITY.md](SECURITY.md).
[AGENTS.md](AGENTS.md) records project rules. The
[changelog](CHANGELOG.md) lists user-visible changes. [Performance
notes](docs/PERFORMANCE.md) describe the synthetic benchmark.
Development installs allow compatible Mutagen updates. App builds pin its version in
`requirements-runtime.txt` and `app/release-dependencies.json`.

## Limitations

- MP3 only. The app ignores other formats when importing files.
- MP3 gain changes in roughly 1.5 dB steps, so tracks may finish above or below the
  selected target. LUFSpot never re-encodes to reach an exact value.
- LUFSpot normalizes each track independently; it does not preserve album-wide
  loudness relationships.
- Already-clipped source audio is not repaired.
- ID3 `RVA2` and Sound Check (`iTunNORM`) values do not change with the gain.
- Downloads are not notarized, so macOS may block the first launch.

LUFSpot remembers the main window's size and position between launches and keeps it
visible if the display arrangement changes. It stores settings in macOS user defaults.
Its analysis cache stays in memory for the current session. Processing writes temporary
files beside the originals and replaces the originals with verified results. The app has no analytics or network
service. Setup and build commands may contact package repositories for declared
dependencies.

## AI use

This project was written entirely by AI. I made most of the product and design
calls, but I haven't read or written a single line in this repo... except this one.

## License

LUFSpot's source is available under the [MIT license](LICENSE).
[Mutagen](https://mutagen.readthedocs.io/en/latest/) uses GPL-2.0-or-later.
The external audio tools retain their own licenses. LUFSpot's MIT license does
not replace dependency licenses; distributing a bundled app requires their
notices and any required corresponding source.
