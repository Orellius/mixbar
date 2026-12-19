import Foundation
import Testing
@testable import MixerCore

@Suite("MixerStateMachine")
struct MixerStateMachineTests {
    @Test("Dragging a muted app slider above 0% unmutes both row and store atomically (v1 regression)")
    func dragMutedSliderUnmutesAtomically() {
        let store = LevelStore(backing: InMemoryBackingStore())
        let app = AudioAppInfo(id: "com.spotify.client", name: "Spotify", processObjects: [10], isPlaying: true)
        var rows = [AppMixerRow(app: app, sliderValue: 0.5, muted: true)]
        store.setSlider(0.5, for: app.id)
        store.setMuted(true, for: app.id)

        // Drag to 60% while muted -> must unmute in memory AND in store.
        MixerReducer.setSlider(0.6, for: app.id, rows: &rows, store: store)
        #expect(rows[0].muted == false)
        #expect(store.isMuted(app.id) == false)
        #expect(abs(rows[0].sliderValue - 0.6) < 1e-5)

        // Mute again, then drag straight to 100% -> must unmute and evict from store.
        MixerReducer.setMuted(true, for: app.id, rows: &rows, store: store)
        #expect(rows[0].muted == true)
        MixerReducer.setSlider(1.0, for: app.id, rows: &rows, store: store)
        #expect(rows[0].muted == false)
        #expect(store.isMuted(app.id) == false)
        #expect(store.storedSliders[app.id] == nil)
    }

    @Test("Row order stays stable while popover is open even when playback flags flip")
    func rowOrderPreservedWhileOpen() {
        let store = LevelStore(backing: InMemoryBackingStore())
        let now = Date(timeIntervalSince1970: 1000)
        var lastPlaying: [String: Date] = [:]

        let alpha = AudioAppInfo(id: "app.a", name: "Alpha", processObjects: [1], isPlaying: true)
        let zebra = AudioAppInfo(id: "app.z", name: "Zebra", processObjects: [2], isPlaying: true)
        let initial = MixerReducer.reconcileRows(
            existing: [],
            live: [zebra, alpha],
            now: now,
            lastPlaying: &lastPlaying,
            preserveOrder: false,
            store: store
        )
        #expect(initial.map(\.id) == ["app.a", "app.z"])

        // Alpha stops playing, Beta starts playing while popover is open.
        // Alpha must stay at index 0, Zebra at index 1, Beta appends at index 2.
        let alphaIdle = AudioAppInfo(id: "app.a", name: "Alpha", processObjects: [1], isPlaying: false)
        let beta = AudioAppInfo(id: "app.b", name: "Beta", processObjects: [3], isPlaying: true)
        let updated = MixerReducer.reconcileRows(
            existing: initial,
            live: [beta, zebra, alphaIdle],
            now: now.addingTimeInterval(2),
            lastPlaying: &lastPlaying,
            preserveOrder: true,
            store: store
        )
        #expect(updated.map(\.id) == ["app.a", "app.z", "app.b"])
    }

    @Test("TapDiff detects PID churn in place and output route changes as rebuild")
    func tapDiffSemantics() {
        let cur = [TapSpec(key: "com.brave.Browser", processObjects: [10, 11], targetOutputUID: "speakers", linearGain: 0.25)]
        let gainOnly = [TapSpec(key: "com.brave.Browser", processObjects: [10, 11], targetOutputUID: "speakers", linearGain: 0.5)]
        let pidChurn = [TapSpec(key: "com.brave.Browser", processObjects: [10, 12], targetOutputUID: "speakers", linearGain: 0.5)]
        let routeChange = [TapSpec(key: "com.brave.Browser", processObjects: [10, 11], targetOutputUID: "headphones", linearGain: 0.25)]

        #expect(MixerReducer.diffTaps(current: cur, desired: cur) == .unchanged)
        #expect(MixerReducer.diffTaps(current: cur, desired: gainOnly) == .updateGainsOnly)
        #expect(
            MixerReducer.diffTaps(current: cur, desired: pidChurn)
                == .updateProcessesInPlace([TapProcessUpdate(key: "com.brave.Browser", outputUID: "speakers", processObjects: [10, 12])])
        )
        #expect(MixerReducer.diffTaps(current: cur, desired: routeChange) == .rebuildNeeded)
    }

    @Test("TapDiff triggers rebuild when sample rate changes even if taps are identical")
    func tapDiffDetectsSampleRateChange() {
        let cur = [TapSpec(key: "com.spotify.client", processObjects: [10], targetOutputUID: "speakers", linearGain: 1.0)]
        #expect(MixerReducer.diffTaps(current: cur, desired: cur, currentSampleRate: 48_000, desiredSampleRate: 48_000) == .unchanged)
        #expect(MixerReducer.diffTaps(current: cur, desired: cur, currentSampleRate: 48_000, desiredSampleRate: 96_000) == .rebuildNeeded)
        #expect(MixerReducer.diffTaps(current: cur, desired: cur, currentSampleRate: 44_100, desiredSampleRate: 48_000) == .rebuildNeeded)
    }

    @Test("DMN watchdog refuses missing plist, tears down after 2s silent denial, survives post-audio pause")
    func watchdogDecisionTable() {
        #expect(
            MixerReducer.evaluateWatchdog(
                hostPlistValid: false,
                activeTapsCount: 0,
                sessionSawAudio: false,
                anyTappedAppPlayingWithPositiveGain: true,
                silentElapsed: 0
            ) == .teardown(.missingUsageDescription)
        )
        #expect(
            MixerReducer.evaluateWatchdog(
                hostPlistValid: true,
                activeTapsCount: 1,
                sessionSawAudio: false,
                anyTappedAppPlayingWithPositiveGain: true,
                silentElapsed: 1.9
            ) == .keepChecking(.checking)
        )
        #expect(
            MixerReducer.evaluateWatchdog(
                hostPlistValid: true,
                activeTapsCount: 1,
                sessionSawAudio: false,
                anyTappedAppPlayingWithPositiveGain: true,
                silentElapsed: 2.0
            ) == .teardown(.deniedOrSilent)
        )
        #expect(
            MixerReducer.evaluateWatchdog(
                hostPlistValid: true,
                activeTapsCount: 1,
                sessionSawAudio: true,
                anyTappedAppPlayingWithPositiveGain: true,
                silentElapsed: 60.0
            ) == .keepChecking(.granted)
        )
    }

    @Test("Watchdog never tears down silent apps when Screen & System Audio Recording is already granted")
    func watchdogSkipsSilentTeardownWhenGranted() {
        #expect(
            MixerReducer.evaluateWatchdog(
                hostPlistValid: true,
                activeTapsCount: 1,
                sessionSawAudio: false,
                screenCaptureGranted: true,
                anyTappedAppPlayingWithPositiveGain: true,
                silentElapsed: 60.0,
                threshold: 8.0
            ) == .keepChecking(.granted)
        )
        #expect(
            MixerReducer.evaluateWatchdog(
                hostPlistValid: false,
                activeTapsCount: 1,
                sessionSawAudio: false,
                screenCaptureGranted: true,
                anyTappedAppPlayingWithPositiveGain: true,
                silentElapsed: 0.0,
                threshold: 8.0
            ) == .teardown(.missingUsageDescription)
        )
    }

    @Test("Selecting current default output clears explicit targetOutputUID")
    func setTargetOutputNormalizesDefault() {
        let store = LevelStore(backing: InMemoryBackingStore())
        let app = AudioAppInfo(id: "com.apple.Music", name: "Music", processObjects: [5], isPlaying: true)
        var rows = [AppMixerRow(app: app, sliderValue: 1.0, muted: false)]

        MixerReducer.setTargetOutput("headphones", defaultOutputUID: "speakers", for: app.id, rows: &rows, store: store)
        #expect(rows[0].targetOutputUID == "headphones")
        #expect(store.outputUID(for: app.id) == "headphones")

        MixerReducer.setTargetOutput("speakers", defaultOutputUID: "speakers", for: app.id, rows: &rows, store: store)
        #expect(rows[0].targetOutputUID == nil)
        #expect(store.outputUID(for: app.id) == nil)
        #expect(rows[0].needsTap == false)
    }
}
