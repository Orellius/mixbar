# Changelog

## 1.1.0 - 2026-12-19

- Added per-device **Bass Boost** (`0%...100%`, `0 dB` to `+12 dB` RBJ low-shelf biquad EQ at `95 Hz`, saved per output UID).
- Added self-excluding global remainder tap (`CATapDescription(stereoGlobalTapButExcludeProcesses:)`) when Bass Boost is above `0%`, with zero overhead and zero tap at `0%`.
- Added `setBassBoost` command and `bassBoost` snapshot field to the control socket protocol.
- Added `BassFilterTests` verifying bypass exactness, frequency response, sweep stability, soft-limit safety, and per-device store persistence.

## 1.0.0 - 2026-12-19

- Initial clean-room release of MixBar:
  - Pure Swift `MixerCore` target (`VolumeCurve`, `DSPMixer`, `LevelStore`, `MixerStateMachine`, `ControlProtocol`) with unit tests.
  - Lock-free `MixerAudio` CoreAudio Process Tap engine with host-plist preflight, 2.0s silent-tap TCC watchdog, `Synchronization.Atomic` gains and peaks, interleaved/planar stream support, live PID updates via `kAudioTapPropertyDescription`, and per-app output routing.
  - Native SwiftUI/AppKit menu-bar popover (`344pt`, `ScrollView`, draggable muted sliders, live peak bars, stable row order, TCC warning banner).
  - Queue-confined UNIX control socket (`setMainMute`, `setAppDevice`, `setBoost`, `reset`) with `setCancelHandler` FD closure.
  - Dynamic certificate signing pipeline in `scripts/bundle.sh` and `scripts/install.sh`.
