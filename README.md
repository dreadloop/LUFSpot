# LUFSpot

A tiny macOS drag-and-drop utility that normalizes **existing MP3 files** so they
behave like Spotify's *Normal* volume for **Local Files** that Spotify itself
does not normalize.

> **Drag MP3 files or folders onto the app → get normalized MP3 copies → done.**

No Terminal, no settings, no target selection. The normalization policy is
hard-coded.

---

## What it does (and does not do)

* **Normalizes loudness to ≈ −14 LUFS** (Spotify *Normal* behaviour) using
  modern **ITU-R BS.1770** analysis (ffmpeg `loudnorm`).
* **Never re-encodes the MP3 audio.** Gain is applied with `mp3rgain`, which
  modifies the MP3 frame / global-gain fields **losslessly** in ~1.5 dB steps.
  There is no `MP3 → PCM → MP3` step anywhere.
* **Avoids clipping.** When boosting, the gain is capped so the resulting
  *true peak* stays at or below **−1 dBTP**.
* **Preserves audio quality, metadata and artwork.** ID3 tags, ReplayGain
  tags, embedded cover art, lyrics and custom frames are left intact; only the
  lossless gain is changed (and the MP3Gain undo metadata is updated correctly).
* **Never modifies your only copy.** It writes **normalized copies** into a
  `Spotify Normalized/` folder and leaves the originals untouched.

---

## Setup (one time)

Requirements: [Homebrew](https://brew.sh) plus `ffmpeg` and `mp3rgain`.

```sh
./setup.sh
```

`setup.sh` checks for Homebrew, installs any missing dependencies, verifies the
tools run, and builds `LUFSpot.app`. It does **not** run on every launch.

> **Unsigned app note:** `LUFSpot.app` is built locally and is not signed, so
> macOS Gatekeeper may block the first launch. If you see *"LUFSpot.app cannot
> be opened"*, right-click the app → **Open**, or clear the quarantine flag:
> `xattr -dr com.apple.quarantine LUFSpot.app`

---

## Normal usage

**Open `LUFSpot.app` directly** and you get a standard drop-target window:

* Drag MP3 files or folders straight onto the dashed **"Drop MP3 files or
  folders here"** zone, **or**
* click **Open Files…** / **Open Folder…** to pick them, **or**
* drag files/folders onto the **app icon** in the Finder/ Dock.

When processing finishes, a result dialog shows the summary and offers buttons
to reveal the **output folder** or open the **CSV report**.

You can keep dropping more files into the window; close the window to quit.
3. Normalized copies appear in a **`Spotify Normalized/`** folder next to
   whatever you dropped:

   * Drop a file `Song.mp3` → `Spotify Normalized/Song.mp3`
   * Drop a folder `Library/` → `Spotify Normalized/Artist/Album/Track.mp3`
     (the dropped folder's *contents* are mirrored; the folder name itself is
     not repeated)
   * Filename collisions get a ` (2)` suffix automatically.

4. When finished, a macOS notification shows the result, e.g.:

   ```
   53 files scanned — 41 normalized — 10 already optimal
   — 0 peak-limited — 2 skipped — 0 warnings — 0 failures
   ```

5. A machine-readable **CSV report** is written alongside the output, e.g.
   `Spotify Normalized/LUFSpot_report_20260812_160327.csv`.

That's it — no Terminal required after setup.

---

## Why −14 LUFS / −1 dBTP?

* **−14 LUFS** approximates Spotify's current *Normal* playback target for Local
  Files that Spotify does not itself normalize. (This replaces the old
  ReplayGain 89 dB / MP3Gain 92 dB targets, which are **not** used here.)
* **−1 dBTP** (true-peak dB below full scale) is a safety margin: it leaves
  headroom so that inter-sample peaking cannot drive the signal into clipping
  after the boost.

### Why results are limited to 1.5 dB steps

MP3 has no continuous gain control. The only lossless way to change volume is
to adjust the codec's **frame / global-gain** values, which are quantized in
approximately **1.5 dB** increments. A "perfect" −14.00 LUFS value would
require re-encoding the audio, which would introduce another lossy generation
— explicitly forbidden by this tool's priorities. So the nearest available
step is chosen; a result such as −14.5 or −13.7 LUFS is the intended, safe
outcome.

**Gain-selection rules**

* *Attenuation* (file too loud): choose the 1.5 dB step whose result is closest
  to −14 LUFS.
* *Boost* (file too quiet): peak safety wins. The boost is limited to the
  largest 1.5 dB step that keeps the true peak ≤ −1 dBTP. If even +1.5 dB would
  be unsafe, **no positive gain is applied** — a naturally quiet, peak-limited
  song is allowed to stay quieter than −14 LUFS. No limiting/compression is
  used.
* *Already optimal*: if the file is already within ≈1 dB of −14 LUFS, **no
  change is made** (this also makes re-processing an already-normalized file a
  no-op — idempotent).

---

## MP3s are not transcoded — how you can verify

The utility demonstrates the no-re-encode guarantee in two independent ways:

1. **Structural checks after every change:** the output keeps the same codec
   (`mp3`), sample rate and bitrate, and a decode-and-correlate test confirms
   the audio is the original signal multiplied by exactly the applied gain
   (relative error well under 0.05 full-scale). A re-encode would fail this.
2. **Independent measurement:** integrated loudness uses ffmpeg `loudnorm`
   (BS.1770) while true peak is measured by a *different* ffmpeg path
   (4× oversampling + `astats`). The result is re-measured after gain is
   applied and compared to the expected shift.

You can also sanity-check any output yourself:

```sh
# integrated loudness + true peak before/after
ffmpeg -i Song.mp3     -af loudnorm=print_format=json -f null -
ffmpeg -i Song_norm.mp3 -af loudnorm=print_format=json -f null -
# codec must stay mp3; bitrate/sample_rate unchanged
ffprobe -show_entries stream=codec_name,bit_rate,sample_rate Song.mp3
ffprobe -show_entries stream=codec_name,bit_rate,sample_rate Song_norm.mp3
```

---

## Report columns

`input_path`, `output_path`, `original_lufs`, `original_tp` (true peak),
`ideal_gain_db`, `peak_limited_max_gain_db`, `actual_mp3_gain_db`,
`resulting_lufs`, `resulting_tp`, `status`, `warnings`.

**Status values**

| Status | Meaning |
| --- | --- |
| `NORMALIZED` | Gain applied (attenuation or safe boost). |
| `ALREADY_OPTIMAL` | Within tolerance of −14 LUFS; no change made. |
| `PEAK_LIMITED` | Would need a boost, but the true peak would exceed −1 dBTP, so it was left alone (or only safely boosted). |
| `SKIPPED` | Not an MP3 (e.g. a `.txt` inside a dropped folder). |
| `ANALYSIS_FAILED` | The file could not be decoded/measured. Source left untouched. |
| `PROCESSING_FAILED` | Gain application failed. Source left untouched. |
| `VERIFICATION_FAILED` | The result failed a post-change check (gain/peak/metadata/re-encode). Original is intact; inspect the output. |

---

## How to interpret warnings

Warnings appear in the CSV `warnings` column and in the notification when
something is off but processing continued. Common cases:

* **Peak-limited boosts** — a quiet track could not be raised to −14 LUFS
  without risking clipping, so it was left quieter than −14 LUFS on purpose.
  This is correct behaviour, not an error.
* **Suspicious input** — if analysis hints the *source* may already be clipped
  or abnormal, it is flagged. This tool is a *normalizer*, not a forensic
  clipping-repair tool; it only guarantees the gain **it** applies is safe.
* **Desired gain exceeded the safety cap** — an extremely quiet file whose
  needed boost is implausibly large; the applied gain was clamped.

---

## Architecture

* `backend/lufspot_core.py` — all normalization logic (analysis, gain
  selection, lossless application, verification, reporting). Pure Python, no UI,
  fully unit-testable.
* `backend/lufspot_cli.py` — the entry point the droplet calls: finds tools,
  processes dropped paths, writes the CSV, shows the macOS notification.
* `LUFSpot.app` — a tiny **native AppKit application** (`app/main.m`, compiled
  at build time). It shows a drop-target window when opened directly, accepts
  drops on the app icon or inside the window, and runs the bundled Python
  backend. No Electron, no web UI, no large framework. The normalization logic
  is identical whether run from the app or from Terminal.
* `tests/test_lufspot.py` — automated tests (gain-selection logic + end-to-end
  pipeline, metadata, failure and idempotency cases).

### Tests

```sh
python3 tests/test_lufspot.py
```

(Requires `ffmpeg`, `ffprobe`, `mp3rgain` on `PATH`. Skipped automatically if
missing.)

---

## Safety notes

* Originals are never modified. Failed items leave the source untouched and an
  incomplete temp file is cleaned up.
* One malformed MP3 does not abort the rest of a folder.
* Paths with spaces, quotes, Unicode, emoji and very long names are handled
  safely (arguments are passed as real strings, never via shell interpolation).
