# Changelog

Notable user-visible changes to LUFSpot. Entries for a release move here from
`Unreleased` when the version is prepared.

## Unreleased

## 2.2.0

### Added

- Hear a change before you normalize. Select a track and press Space or click the play
  button to play it, then press the Left and Right Arrow keys to switch between **Before**
  and **After** without losing your place. Playing never changes the file.
- LUFSpot can be installed with Homebrew: `brew install --cask dreadloop/tap/lufspot`.

### Changed

- The app has a new icon: a loudness meter with its needle in the green. It adapts to the
  default, dark, clear, and tinted icon styles in macOS.

## 2.1.0

### Added

- The Dock icon shows a progress bar while LUFSpot analyzes, normalizes, or restores tracks.

### Changed

- Adding or removing tracks no longer clears the planned gains of the other tracks. Tracks
  without results show **Needs analysis**.

## 2.0.0

### Added

- **Restore Original** in the row and File menus undoes the gain changes recorded in a
  file, including any that MP3Gain or a similar tool made before LUFSpot. It verifies the
  result before replacing the file.

### Changed

- **Normalizing now replaces your original files** instead of saving copies. Each new
  version must pass every check and be undoable first, and LUFSpot keeps no backup. A
  replaced file gets a new modified date and keeps its creation date, Finder tags, other
  extended attributes, and permissions.
- Locked files, read-only files, and files with more than one hard link are refused with
  a reason. A symbolic link stays in place, and the file it points to is replaced.
- The **LUFSpot Normalized Audio** and **Normalized Audio** folders are now ordinary
  folders, so imports no longer skip them. Existing copies stay where they are.
- Each track shows **Processing** while it is being analyzed, normalized, or restored.
- Tracks from an added folder are listed by name, in the same order as Finder.
- VoiceOver announces the drop area when files are dragged over the list.
- Analyzing and normalizing are faster. In tests with four generated tracks, analyzing was
  at least 2 times faster and normalizing at least 2.8 times faster.
- Loudness readings are closer to the BS.1770 standard, mostly for tracks of a few
  seconds. A track near a rounding boundary may get a gain one step different from before.

### Fixed

- Normalizing no longer refuses some very loud or very quiet tracks because of rounding in
  the decoded audio.
- ReplayGain values in ID3 and APE tags now change with the gain, so ReplayGain players no
  longer play normalized tracks at the wrong level. **Restore Original** changes them back.
- Tracks with MP3Gain's album range tag can be normalized. They were refused before.
- A track with an APE tag at its start is still refused, but the message now says why.

### Removed

- The save folder settings, **Open Output Folder**, and **Reveal Last Output** are gone.
- Normalizing no longer writes a CSV report, and **Open Report** is gone from
  notifications. Existing reports stay where they are.

## 1.1.0

### Added

- LUFSpot remembers the main window's size and position and keeps the window visible
  if the display arrangement changes.
- The File menu has the list and batch actions, and right-clicking a row adds the
  analyze, normalize, and remove actions.
- Dropping files onto a populated list tints it instead of hiding it.

### Changed

- The main window, Settings, Help, alerts, and empty list are redesigned. Controls take
  fewer rows, measurements are right-aligned, and Status shows a colored indicator
  beside readable text. The default window is 720 × 500 and the minimum is 640 × 400.
- Verified copies go in **LUFSpot Normalized Audio**. Imports skip both that folder and
  the earlier **Normalized Audio** folder, and existing copies stay where they are.
- **Target Volume** is now **Target loudness**, and other messages and labels are shorter
  and more specific. Tool failure reasons, including those in CSV reports, no longer
  contain full input paths or memory addresses.
- Normalized rows and their CSV reasons say "Boosted by" or "Reduced by" instead of
  repeating the plan.
- Batch summaries say "processed" instead of "scanned".
- The app has a new icon.

### Fixed

- True peaks at or above 0 dBTP show a plus sign in the table, and in the reason when
  a boost is refused at the peak ceiling.
- The target field's minus sign sits next to the number.
- The summary no longer says "0 ready remaining" after everything is normalized.
- Batch summaries count warnings separately from failures and leave out empty groups.

## 1.0.0

Initial release.
