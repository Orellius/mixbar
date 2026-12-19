# MixBar

Windows-style per-app volume mixer for macOS using CoreAudio Process Taps. No virtual audio driver, no kernel extension, zero audio-path overhead when every app sits at 100%.

## Features

- Per-app volume sliders with quadratic perceptual taper (`0.5` = `-12 dB`) and 5ms click-free ramping.
- Optional `150%` boost mode (`2.0x` gain) paired with a soft limiter to prevent clipping.
- Per-app mute (dragging a muted slider unmutes immediately and restores remembered level on unmute).
- Per-app output routing (one private aggregate per target output UID).
- Output device switcher (switches both default and system outputs) with main volume and mute.
- Live peak meter bars on tapped apps while the popover is open (20Hz polling, zero CPU when closed).
- Fail-safe TCC protection: verifies `NSAudioCaptureUsageDescription` on the host bundle and auto-releases taps if macOS returns silence for 2.0s during active playback.
- Race-free UNIX control socket at `~/Library/Application Support/com.orellius.mixbar/control.sock`.

## Build & Install

```sh
./scripts/install.sh
```

Builds a release `MixBar.app`, signs it with your local `Apple Development` or `Developer ID Application` certificate so TCC grants survive rebuilds, installs to `/Applications/MixBar.app`, and launches it.

## Control Socket

Line-delimited JSON commands:
- `{"cmd":"state"}`
- `{"cmd":"subscribe"}`
- `{"cmd":"setLevel","bundleId":"...","level":50}`
- `{"cmd":"mute","bundleId":"...","muted":true}`
- `{"cmd":"setAppDevice","bundleId":"...","uid":"..."}` (`null` for system default)
- `{"cmd":"setDevice","uid":"..."}`
- `{"cmd":"setMainVolume","level":80}`
- `{"cmd":"setMainMute","muted":true}`
- `{"cmd":"setBoost","enabled":true}`
- `{"cmd":"reset"}`

## URL Scheme

`open mixbar://open` opens and focuses the popover.
