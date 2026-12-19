# Changelog

## 1.2.5 (2026-12-19)

### Fixed
- Set `0755` permissions on the staged `MixBar.app` bundle root in `scripts/bundle.sh` instead of inheriting `mktemp -d`'s `0700`, fixing multi-user `/Applications` access on Homebrew Cask installs.

## 1.2.4 (2026-12-19)

### Changed
- Relicensed MixBar under GNU AGPL-3.0 (`AGPL-3.0-only`) to protect the CoreAudio Process Tap and feedforward limiter architecture from closed-source repackaging.
- Added prebuilt `MixBar-v1.2.4.zip` release artifact and Homebrew Cask (`brew install --cask orellius/tap/mixbar`).
- Added install guide and factual comparison table to `README.md`.

## 1.2.3 (2026-12-19)

### Fixed
- Prevented false-positive "System Audio Permission Blocked" teardown when macOS TCC has already granted access and an app (such as a game or browser) holds an open zero-filled output stream, by checking non-prompting `CGPreflightScreenCaptureAccess()` in `TapEngine.hasScreenCapturePermission()` and `MixerReducer.evaluateWatchdog`.
- Latched `rawSawAudio` for the process lifetime across tap rebuilds and teardowns (cleared only on explicit `resetPermissionProbe()`), preventing false positives after idle or reset cycles.

### Changed
- Raised the fallback silence threshold for unverified audio-only permission launches from `3.5s` to `8.0s`.

## 1.2.2 (2026-12-19)

### Fixed
- Guarded `MixerCoordinator.updateSecondaryRateListeners` against duplicate CoreAudio device UIDs with `Dictionary(_:uniquingKeysWith:)` and cleared `secondaryRateTokens` immediately on `engine.teardownAll()` in `tickWatchdog`, `resetApps`, and `resetAll`.
- Reused `DeviceController.nominalSampleRate(of:)` for aggregate sample-rate fallbacks in `TapEngine` to enforce `isFinite && > 0`.

## 1.2.1 (2026-12-19)

### Fixed
- Aligned `DeviceAggregate.sampleRate` initialization in `TapEngine.build` with `liveSampleRate()` (preferring the physical `outputUID` device nominal sample rate) to prevent false `.rebuildNeeded` loops on virtual devices.
- Updated `MixerCoordinator.updateSecondaryRateListeners` to bind to active `engine.currentSpecs`, clear listeners when engine apply fails, and track `(AudioObjectID, ListenerToken)` per UID so reconnected devices with new object IDs re-register cleanly.
- Hardened `BassFilter.processOutputs` to advance `logicalCh` before the `frameCount > frameOffset` guard (preserving channel state indices on mismatched buffer lengths) and to update `cachedAmount` only when `endCoeffs` is recomputed.

## 1.2.0 (2026-12-19)

### Added
- Stereo-linked feedforward peak limiter (`OutputLimiter`, modeled after arXiv:2411.04337 Eq. 1-11 with `-0.6 dBFS` threshold and separate attack/release constants) before the safety `softLimit` ceiling, keeping full-scale `+10 dB` `50 Hz` bass boost under `2%` THD instead of `32.1%` static waveshaping distortion and leaving audio below threshold bit-exact.
- Unit tests covering `S = 1.0` frequency response, `192 kHz` DC precision, zipper-free fast sweep continuity, steady-state `50 Hz` THD, stereo-linked L/R balance, limiter transparency, and sample-rate-triggered rebuilds.

### Changed
- Upgraded Bass Boost low-shelf biquad (`BassFilter`) to `Double`-precision TDF-II with `S = 1.0` steepest monotonic slope, `0 dB` pre-trim, `exp2` coefficient math, sample-rate-normalized exponential one-pole smoothing (`25 ms` tau), and per-sample linear coefficient interpolation to remove chunk-boundary zipper noise.

### Fixed
- Fixed silent sample-rate transition bug by comparing live device `NominalSampleRate` in `MixerReducer.diffTaps` and `TapEngine.apply`, sizing `maxOutputBuffers` dynamically, and registering `NominalSampleRate` listeners on secondary routed output devices in `MixerCoordinator`.

## 1.1.0 (2026-12-19)

### Added
- Per-device Bass Boost (`0%` to `100%`, `0 dB` to `+12 dB` RBJ low-shelf biquad EQ at `95 Hz`, saved per output UID).
- Self-excluding global remainder tap (`CATapDescription(stereoGlobalTapButExcludeProcesses:)`) when Bass Boost is above `0%`, with zero overhead and zero tap at `0%`.
- `setBassBoost` command and `bassBoost` snapshot field in the control socket protocol.
- `BassFilterTests` verifying bypass exactness, frequency response, sweep stability, soft-limit safety, and per-device store persistence.

## 1.0.0 (2026-12-19)

### Added
- Initial release of MixBar:
  - Pure Swift `MixerCore` target (`VolumeCurve`, `DSPMixer`, `LevelStore`, `MixerStateMachine`, `ControlProtocol`) with unit tests.
  - Lock-free `MixerAudio` CoreAudio Process Tap engine with host-plist preflight, silent-tap TCC watchdog, `Synchronization.Atomic` gains and peaks, interleaved/planar stream support, live PID updates via `kAudioTapPropertyDescription`, and per-app output routing.
  - Native SwiftUI/AppKit menu-bar popover (`344pt`, `ScrollView`, draggable muted sliders, live peak bars, stable row order, TCC warning banner).
  - Queue-confined UNIX control socket (`setMainMute`, `setAppDevice`, `setBoost`, `reset`) with `setCancelHandler` FD closure.
  - Dynamic certificate signing pipeline in `scripts/bundle.sh` and `scripts/install.sh`.
