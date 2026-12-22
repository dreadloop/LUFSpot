# Changelog

Notable user-visible changes to LUFSpot. Entries for a release move here from
`Unreleased` when the version is prepared.

## Unreleased

- Normalizing no longer writes a CSV report, and **Open Report** is gone from
  notifications. Existing reports stay where they are. **Open Output Folder** appears
  only when there are copies to show.
- Each track shows **Processing** while it is being analyzed or normalized.
- VoiceOver announces the drop area when files are dragged over the list.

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
