# MixBar

MixBar is a macOS menu-bar volume mixer built on CoreAudio Process Taps. It installs no virtual audio driver or kernel extension and adds zero audio-path overhead when every app sits at 100%.

## Install

**Homebrew (recommended):**

```sh
brew install --cask orellius/tap/mixbar
```

**Direct download:** grab `MixBar-v1.2.5.zip` from [GitHub Releases](https://github.com/Orellius/mixbar/releases/latest), unzip, and drag `MixBar.app` into `/Applications`.

> First launch note: ad-hoc signed builds may require right-click -> Open (or `xattr -cr /Applications/MixBar.app`). Grant **System Audio Recording** when prompted so CoreAudio can tap per-app streams.

## Comparison

| Feature | MixBar | SoundSource | Background Music |
| --- | --- | --- | --- |
| Price & license | Free (`AGPL-3.0`) | Paid commercial | Free (`GPL-2.0`) |
| Audio engine | CoreAudio Process Taps (`macOS 15+`) | Virtual driver / ACE / ARK | Virtual audio driver |
| Overhead at 100% / 0% bass | Zero taps created | Always routed | Always routed |
| Bass boost & limiter | 95 Hz RBJ biquad + arXiv feedforward limiter (`< 2%` THD) | 10-band EQ / effects | None |
| Per-app output routing | Yes (private aggregate devices) | Yes | No |
| Automation / IPC | Local UNIX JSON socket + `mixbar://open` | Shortcuts / AppleScript | Limited |

## Requirements

- macOS 15.0 or later
- Swift 6.0 (Xcode Command Line Tools or Xcode)

## What it does

- **Per-app volume sliders** with a quadratic perceptual taper (`0.5` maps to `-12 dB`) and `5 ms` linear gain ramping.
- **Optional 150% boost mode** extending slider gain linearly to `2.0x` (`+6 dB`) behind the limiter and safety soft-clipper.
- **Per-device Bass Boost** from `0%` to `100%` (`0 dB` to `+12 dB` at `95 Hz`) using a `Double`-precision TDF-II RBJ low-shelf biquad (`S = 1.0`, `0 dB` pre-trim), `25 ms` sample-rate-normalized exponential smoothing, and per-sample coefficient interpolation. At `0%`, no global remainder tap is created. While above `0%`, non-excluded apps playing to secondary outputs route through the default output.
- **Stereo-linked feedforward peak limiter** modeled on [arXiv:2411.04337](https://arxiv.org/abs/2411.04337) (`-0.6 dBFS` threshold, `0.3 ms`/`0.4 ms` attack, `150 ms`/`120 ms` release). It keeps a full-scale `+10 dB` `50 Hz` sine wave under `2%` THD and leaves audio below threshold bit-exact.
- **Per-app mute and output routing** using one private CoreAudio aggregate device per target output UID. Dragging a muted slider above `0%` unmutes it immediately.
- **Sample-rate change handling** watching `kAudioDevicePropertyNominalSampleRate` on both the default output and routed secondary outputs, rebuilding aggregates when the live rate changes by more than `1.0 Hz`.
- **Output device switcher** updating both default and system outputs, with main volume and mute controls.
- **Live peak meters** polled at `20 Hz` only while the popover is open.
- **TCC fail-safe checks** verifying `NSAudioCaptureUsageDescription` on the host bundle, reading `CGPreflightScreenCaptureAccess()` so silent apps do not trip false blocks when permission is already granted, and releasing taps after `8.0s` of silence when audio permission cannot be verified.
- **UNIX control socket** for scripting and automation.

## Build and install

```sh
./scripts/install.sh
```

`scripts/install.sh` builds a release `MixBar.app`, signs it with your local `Apple Development` or `Developer ID Application` certificate so macOS TCC grants survive rebuilds, replaces `/Applications/MixBar.app` atomically, and launches it. If no certificate is present, `scripts/bundle.sh` falls back to ad-hoc signing, which resets TCC grants on rebuild.

Run tests and strict compilation directly with SwiftPM.

```sh
swift test
swift build -c release -Xswiftc -warnings-as-errors
```

## Permissions

MixBar requires `NSAudioCaptureUsageDescription` in its bundle `Info.plist` and macOS permission under **System Settings > Privacy & Security > Screen & System Audio Recording** (or **System Audio Recording Only**). MixBar never records or stores audio.

## Architecture

| Target | Responsibility |
| --- | --- |
| `MixerCore` | Pure Swift DSP (`BassFilter`, `OutputLimiter`, `DSPMixer`, `VolumeCurve`), state reducer (`MixerReducer`), `LevelStore`, and `ControlProtocol`. Zero `AppKit` or `CoreAudio` imports. |
| `MixerAudio` | CoreAudio Process Tap engine (`TapEngine`), lock-free `RenderState` IOProc, device listeners (`DeviceController`), and process grouping (`ProcessCatalog`). |
| `MixBar` | SwiftUI and AppKit menu-bar app, `MixerCoordinator`, `ControlServer` UNIX socket daemon, and login-item integration. |

## Control socket

MixBar listens on `~/Library/Application Support/com.orellius.mixbar/control.sock` (`0600`) and accepts line-delimited JSON commands.

| Command | Example |
| --- | --- |
| State snapshot | `{"cmd":"state"}` |
| Subscribe to changes | `{"cmd":"subscribe"}` |
| Set app level | `{"cmd":"setLevel","bundleId":"com.example.App","level":50}` |
| Mute or unmute app | `{"cmd":"mute","bundleId":"com.example.App","muted":true}` |
| Route app output (`null` for default) | `{"cmd":"setAppDevice","bundleId":"com.example.App","uid":"..."}` |
| Switch default output | `{"cmd":"setDevice","uid":"..."}` |
| Set main volume | `{"cmd":"setMainVolume","level":80}` |
| Mute or unmute main output | `{"cmd":"setMainMute","muted":true}` |
| Set Bass Boost (`0` to `100`) | `{"cmd":"setBassBoost","level":40}` |
| Toggle `150%` boost mode | `{"cmd":"setBoost","enabled":true}` |
| Reset all app levels and Bass Boost | `{"cmd":"reset"}` |

## URL scheme

`open mixbar://open` opens and focuses the popover.

## License

[AGPL-3.0](LICENSE)
