# README image capture

How the README images were made, so they can be recaptured when the window changes.

| File | Size | Shows |
| --- | --- | --- |
| `icon.png` | 256x256 | The app icon in its default appearance |
| `analyzed.png` | 2160x1040 | Twelve MP3s after Analyze All, with loudness, true peak, planned gain, and status |
| `analyze-and-normalize.gif` | 1500x722, 10 fps | Pressing Analyze All, then Normalize All, until every row finishes |

## Ground rules

- Use only the fixtures below and a scratch copy of the app with its own preferences. Never capture a personal library, history, or account.
- Capture only the app's window with `screencapture -x -o -l <window id>`, taking the ID from `CGWindowListCopyWindowInfo`. Never capture the full screen.
- Start with the screen unlocked and leave the mouse and keyboard alone while frames are taken. Notifications and other windows can appear in the capture.
- Launch the app in the foreground. A window started in the background can render blank.
- Captures are Display P3. Convert them to sRGB with `sips -m "/System/Library/ColorSync/Profiles/sRGB Profile.icc" <file>` before compressing.

## Icon

After changing `app/AppIcon.icon`, export `icon.png` again from the repository root:

```sh
"$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool" app/AppIcon.icon \
  --export-image --output-file docs/images/icon.png --platform macOS --rendition Default \
  --width 256 --height 256 --scale 1
sips -m "/System/Library/ColorSync/Profiles/sRGB Profile.icc" docs/images/icon.png
pngquant --quality 85-98 --strip --force --output docs/images/icon.png docs/images/icon.png
```

## Fixtures

Twelve generated MP3s with invented titles: Clover, Ember Street, Escapement, Ferry at Dawn, Harbor Lights, Long Grass, Low Tide, Night Market, Paper Fire, Salt Air, Second Hand, and Winding Down. Make them from ffmpeg noise and sine sources (`anoisesrc` plus `sine`, encoded with `libmp3lame`) at different levels, so the list shows a spread of gains. Make each about 2.5 minutes long, so Processing stays visible in the animation. Make one already at the target loudness and one limited by true peak, so both of those statuses appear. Confirm that every ready fixture normalizes before recording.

## App

1. Build the app, copy it to a scratch folder, change its bundle ID to `dev.capture.lufspot`, and sign the copy ad hoc. This keeps the capture out of your own preferences.
2. Copy the fixtures to a scratch folder. Normalizing replaces them, so make fresh copies for each take.
3. Open the copies in a new foreground instance with `open -n -a <scratch app> <scratch>/*.mp3`.
4. Resize the window to 1080x520 points through the Accessibility API.

## Capture

Capture the window continuously with `screencapture -x -o -l <window id>`. Press Analyze All through the Accessibility API and keep about 70 frames. Take `analyzed.png` from the settled analyzed state. Then press Normalize All and keep about 110 frames.

Convert the still to sRGB and compress it with `pngquant --quality 85-98`.

For the animation, drop repeated frames by checksum: keep up to 14 for the first and long holds, 22 for the last, and up to 4 for the rest. Overlay a pointer image that moves with smoothstep easing to Analyze All, then to Normalize All. Build it with:

```sh
gifski --fps 10 --width 1500 --quality 92 -o analyze-and-normalize.gif frames/*.png
```

Afterwards, run `defaults delete dev.capture.lufspot` and remove the scratch app and fixture copies.

## Before committing

- Look at every still and a contact sheet of each animation (ffmpeg `tile` filter) for names, home-folder paths, notifications, other windows, and the real pointer.
- Run `exiftool` on each image and confirm it carries no EXIF, XMP, or tool metadata.
- Keep each animation under about 5 MB, and update the README alt text if the content changed.
