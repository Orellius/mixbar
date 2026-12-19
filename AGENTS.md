# MixBar

- Purpose: Windows-style per-app volume mixer and bass boost for macOS using CoreAudio Process Taps
- Repository: `github.com/Orellius/mixbar` (public, MIT)
- Commands:
  - Dev: `swift run MixBar`
  - Test: `swift test`
  - Build: `swift build -c release -Xswiftc -warnings-as-errors`
  - Install: `./scripts/install.sh`
- Versioning: SemVer (`vMAJOR.MINOR.PATCH`) + `CHANGELOG.md` + `scripts/bundle.sh` lockstep bump on every `feat`, `fix`, or breaking PR.
- Architecture constraints:
  - Keep `MixerCore` pure Swift with zero `AppKit` or `CoreAudio` imports so unit tests stay fast.
  - Keep `RenderState.render`, `DSPMixer.mixRaw`, `BassFilter.processOutputs`, and `OutputLimiter.processOutputs` zero-allocation and lock-free.
  - Never add `NSAudioCaptureUsageDescription` bypasses; fail closed when the host bundle omits it.
