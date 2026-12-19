# Changelog

## 1.0.0 - 2026-12-19

- Initial clean-room release of MixBar:
  - Pure Swift `MixerCore` target (`VolumeCurve`, `DSPMixer`, `LevelStore`, `MixerStateMachine`, `ControlProtocol`) with unit tests.
  - Lock-free `MixerAudio` CoreAudio Process Tap engine with host-plist preflight, 2.0s silent-tap TCC watchdog, `Synchronization.Atomic` gains and peaks, interleaved/planar stream support, live PID updates via `kAudioTapPropertyDescription`, and per-app output routing.
  - Native SwiftUI/AppKit menu-bar popover (`344pt`, `ScrollView`, draggable muted sliders, live peak bars, stable row order, TCC warning banner).
  - Queue-confined UNIX control socket (`setMainMute`, `setAppDevice`, `setBoost`, `reset`) with `setCancelHandler` FD closure.
  - Dynamic certificate signing pipeline in `scripts/bundle.sh` and `scripts/install.sh`.
