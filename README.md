# OBSBOT Overlay

A small macOS menu-bar app for the OBSBOT Tiny SE webcam. It replaces OBSBOT
Center for four things: pan/tilt, zoom, face tracking on/off, and a live
preview. It also remembers your tracking and zoom settings and puts them back
every time the camera is plugged in.

The design is variant B ("Radar pad") from `prototype/index.html?variant=b`.

## Build

You need Xcode or the Command Line Tools (Swift 6), and macOS 14 or later.

```sh
scripts/build-app.sh
```

This produces `build/OBSBOT Overlay.app` and the command-line tool
`build/obsbot`.

The script picks a signing identity in this order:

1. `$SIGN_IDENTITY`
2. the one-line file `.signing-identity` (not committed)
3. ad hoc

With a real identity, the camera permission survives rebuilds. An ad-hoc
signature makes macOS ask again after every build. To list the identities on
this Mac, run `security find-identity -p codesigning -v`, then copy the
40-character hash into `.signing-identity`.

The app runs under the hardened runtime with the entitlements in
`Resources/ObsbotOverlay.entitlements`. It needs
`com.apple.security.device.camera` there: without it, macOS refuses the camera
without showing any prompt.

## Run

```sh
open "build/OBSBOT Overlay.app"
```

To keep it, move it to `/Applications` first. You can then turn on **Open at
Login** from the menu-bar icon.

- **⌃⌥⇧⌘C** (control + option + shift + command + C) opens or closes the
  overlay. This is the default. To change it, use the menu-bar icon → **Change
  Shortcut…** and press the new combination. It must include ⌃, ⌥ or ⌘. Esc
  cancels, **Reset to ⌃⌥⇧⌘C** restores the default, and if another app already
  uses the combination the window says so. The new shortcut works at once and is
  remembered. The menu and the panel always show the current one.
- The overlay also closes when it loses focus.
- The first time it opens, macOS asks for camera access. The preview needs it;
  the controls do not.
- The live picture fills the field. The grid, the solid rectangle (where the
  camera points) and the dashed rectangle (where you sent it) are drawn on top.

| Key                   | Action                                                                                                                                                                                                                                                                                                              |
| --------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| ← → ↑ ↓ or h l k j    | move while held, with ease-in and ease-out. A tap is a small step. Hold ⇧ for faster moves                                                                                                                                                                                                                          |
| click / drag in field | aim there (drag the rectangle, or click anywhere). The gimbal travels there at a limited, eased speed                                                                                                                                                                                                               |
| joystick (circle)     | press anywhere in the circle and drag: direction = pan/tilt, distance from centre = speed (slow inside the dashed ring, fast at the edge). Springs back on release                                                                                                                                                  |
| `+` / `=` / `i`       | zoom in by one step (13 steps, 1.0× to 4.0×)                                                                                                                                                                                                                                                                        |
| `-` / `o`             | zoom out by one step                                                                                                                                                                                                                                                                                                |
| scroll / pinch        | zoom with the pointer anywhere over the panel. Away from you (wheel up, two fingers up) zooms in, whatever the natural-scrolling setting. One wheel notch = one step; trackpad: one step per ~28 pt, momentum ignored, at most ~11 steps/s. Flip: `defaults write local.obsbot-overlay invertScrollZoom -bool true` |
| `f`                   | face tracking on/off (remembered)                                                                                                                                                                                                                                                                                   |
| `c`                   | recentre                                                                                                                                                                                                                                                                                                            |
| `s`                   | sleep / wake the camera (also the Sleep button and the menu)                                                                                                                                                                                                                                                        |
| `a`                   | autofocus on/off (also the Autofocus switch in the Focus row)                                                                                                                                                                                                                                                       |
| `n` / `m`             | manual focus nearer / farther, 1 step of 0–100 per press (holding repeats). Turns autofocus off                                                                                                                                                                                                                     |
| Return                | wake the camera                                                                                                                                                                                                                                                                                                     |
| Esc or the shortcut   | close                                                                                                                                                                                                                                                                                                               |

**Moving while tracking is on.** The move keys still work. Tracking pauses while
you hold a key and comes back about 2 seconds after you let go. The panel shows
a countdown. Your remembered tracking setting stays on.

**What is remembered.** Face tracking, zoom, focus (auto, or the manual value)
and the gimbal position are all saved. Tracking, zoom and focus are saved when
you change them in the app. The position is updated every 2 s while the camera
is awake and still. All of them are saved again when you put the camera to
sleep, close the overlay or quit the app.

The settings are put back at app launch, on plug-in and on wake, once the gimbal
has unfolded. The app never wakes the camera to do this. The order is:

1. zoom and focus;
2. tracking;
3. the position, with the same gentle move as clicking in the picture.

The position is put back only when tracking is remembered off. With tracking on,
the camera aims itself. Settings changed with other tools are overwritten.
Menu-bar icon → **Restore Saved Camera Settings** applies them by hand.

**Sleep.** When you put the camera to sleep, it stays asleep. Move, zoom and
tracking keys do nothing until you press `s` or Return. The app never wakes it
on its own. If a call app wakes the camera, the app accepts that. While another
app is streaming, the camera refuses to sleep, and the panel says so. The app
stops its own preview before it sends sleep.

**Wrong pan direction?** Use the menu-bar icon → **Invert Pan Direction**.

The menu-bar icon also has **Re-apply Tracking & Zoom Now** and **Show Log**.
The log is at `~/Library/Logs/ObsbotOverlay.log`.

## Diagnostics

- Every joystick or aim move writes an "analog trace" to the log. Each line
  shows the stick, the target speed, the wanted and sent speeds, and the
  position.
- If the gimbal moves more than 4° after a stop without a command, the log gets
  an `UNCOMMANDED MOVE` line.
- `defaults write local.obsbot-overlay traceUSB -bool true` logs every USB SET.
- Tuning experiments without a rebuild:
  `defaults write local.obsbot-overlay tuning.<name> -float <v>`. Names:
  analogAccel, analogDecel, analogSmoothing, joystickMax, joystickExponent,
  fastCruise, aimCruise, aimDecel.

## Command-line tool

`build/obsbot` uses the same code as the app:

```sh
build/obsbot status                   # awake, AI mode, zoom, pan/tilt
build/obsbot wake | sleep
build/obsbot track on|off
build/obsbot zoom 0..12
build/obsbot pt <pan> <tilt>          # degrees
build/obsbot move <pan> <tilt> <ms>   # -1/0/1, then stop
build/obsbot controller 30 tracking on zoom 4   # run the app's restore logic headless
build/obsbot measure uvc|vendor <speed> <ms>    # constant-speed pan, samples position over time
build/obsbot measure ramp|vramp <max> <ms> <rampMs>
```

## Debug flags (for testing without a keyboard)

```sh
"build/OBSBOT Overlay.app/Contents/MacOS/ObsbotOverlay" --no-preview --show \
  --debug-keys "wait:1000 down:h wait:600 up:h tap:i tap:f" --quit-after 10
"build/OBSBOT Overlay.app/Contents/MacOS/ObsbotOverlay" --snapshot /tmp/shots   # PNGs of each state
# --debug-keys also accepts: tap:s  aim:<pan>,<tilt>[,final]
# --debug-stream <sec>: open the video stream without the panel
# --debug-set-shortcut <carbonKeyCode>,<carbonModifiers> / --debug-reset-shortcut: change the hotkey
```

## Layout

- `Sources/CUSB`: C wrapper around IOUSBLib. It sends endpoint-0 control
  transfers without opening the device.
- `Sources/ObsbotKit`: the protocol (`Protocol.swift`), the device
  (`Device.swift`), and `CameraController`. The controller handles attach and
  detach notifications, polling, restoring settings on attach/launch/wake,
  keeping tracking in line with the remembered setting, the nudge, and
  wake-before-command.
- `Sources/ObsbotOverlay`: the app (menu-bar item, Carbon hotkey, panel, SwiftUI
  view, AVFoundation preview).
- `Sources/obsbot`: the command-line tool.
- `Tests/ObsbotKitTests`: frame/CRC and status-decoding tests (`swift test`).
