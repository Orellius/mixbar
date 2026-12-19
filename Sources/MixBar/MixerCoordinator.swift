import AppKit
import Combine
import CoreAudio
import Foundation
import MixerAudio
import MixerCore

@MainActor
final class MixerCoordinator: ObservableObject {
    @Published private(set) var outputs: [OutputDevice] = []
    @Published private(set) var currentOutput: AudioObjectID = 0
    @Published private(set) var currentOutputUID: String?
    @Published private(set) var mainVolume: Float?
    @Published private(set) var mainMuted = false
    @Published private(set) var bassBoost: Float = 0
    @Published private(set) var rows: [AppMixerRow] = []
    @Published private(set) var icons: [String: NSImage] = [:]
    @Published private(set) var permissionStatus: PermissionStatus = .unknown
    @Published private(set) var boostEnabled = false

    private let store = LevelStore()
    private let engine = TapEngine()
    private var lastNonZeroBass: Float = 0.5
    private var lastPlaying: [String: Date] = [:]
    private var popoverOpen = false
    private var externalWatchers = 0
    private var systemTokens: [ListenerToken] = []
    private var deviceTokens: [ListenerToken] = []
    private var secondaryRateTokens: [String: (deviceID: AudioObjectID, token: ListenerToken)] = [:]
    private var pollTimer: Timer?
    private var pollIntervalCurrent: TimeInterval?
    private var meterTimer: Timer?
    private var watchdogTimer: Timer?
    private var coalesceRebuildWork: DispatchWorkItem?
    private var unitySettleWork: DispatchWorkItem?
    private var silentSinceUptime: TimeInterval?

    var maxSlider: Float { store.maxSlider }

    init() {
        boostEnabled = store.boostEnabled
        if !TapEngine.verifyHostUsageDescription() {
            permissionStatus = .missingUsageDescription
        }
        systemTokens = DeviceController.watchSystemChanges { [weak self] in
            Task { @MainActor in
                self?.systemTopologyChanged()
            }
        }
        refresh()
    }

    // MARK: - Lifecycle

    func popoverOpened() {
        popoverOpen = true
        refresh(preserveOrder: false)
        retimeTimers()
    }

    func popoverClosed() {
        popoverOpen = false
        retimeTimers()
    }

    func setExternalWatcherCount(_ count: Int) {
        let clamped = max(0, count)
        let grew = clamped > externalWatchers
        externalWatchers = clamped
        if grew {
            refresh(preserveOrder: popoverOpen)
        }
        retimeTimers()
    }

    func shutdown() {
        pollTimer?.invalidate()
        pollTimer = nil
        pollIntervalCurrent = nil
        meterTimer?.invalidate()
        meterTimer = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        coalesceRebuildWork?.cancel()
        unitySettleWork?.cancel()
        systemTokens.removeAll()
        deviceTokens.removeAll()
        secondaryRateTokens.removeAll()
        engine.teardownAll()
    }

    func retryPermissionCheck() {
        silentSinceUptime = nil
        engine.resetPermissionProbe()
        guard TapEngine.verifyHostUsageDescription() else {
            permissionStatus = .missingUsageDescription
            return
        }
        permissionStatus = .unknown
        syncEngine()
        retimeTimers()
    }

    // MARK: - Refresh & Listeners

    func refresh(preserveOrder: Bool? = nil) {
        let shouldPreserve = preserveOrder ?? popoverOpen
        let device = DeviceController.defaultOutput
        let outputChanged = device != currentOutput
        if outputChanged {
            currentOutput = device
            currentOutputUID = DeviceController.uid(of: device)
            attachDeviceListeners(for: device)
        }
        let nextBass = currentOutputUID.map { store.bassBoost(for: $0) } ?? 0
        if nextBass != bassBoost {
            bassBoost = nextBass
            if nextBass > 0.001 { lastNonZeroBass = nextBass }
        }
        let nextOutputs = DeviceController.outputs()
        if nextOutputs != outputs {
            outputs = nextOutputs
        }
        let nextVolume = DeviceController.volume(of: device)
        if nextVolume != mainVolume {
            mainVolume = nextVolume
        }
        let nextMuted = DeviceController.isMuted(device)
        if nextMuted != mainMuted {
            mainMuted = nextMuted
        }

        let snap = ProcessCatalog.current()
        if Set(snap.icons.keys) != Set(icons.keys) {
            icons = snap.icons
        }
        let reconciled = MixerReducer.reconcileRows(
            existing: rows,
            live: snap.apps,
            now: Date(),
            lastPlaying: &lastPlaying,
            gracePeriod: 20,
            preserveOrder: shouldPreserve,
            store: store
        )
        if reconciled != rows {
            rows = reconciled
        }

        if outputChanged {
            scheduleCoalescedRebuild(after: 0.10)
        } else if !isPermissionBlocked {
            syncEngine()
        }
        retimeTimers()
    }

    private var isPermissionBlocked: Bool {
        permissionStatus == .deniedOrSilent || permissionStatus == .missingUsageDescription
    }

    private func systemTopologyChanged() {
        refresh(preserveOrder: popoverOpen)
    }

    private func attachDeviceListeners(for device: AudioObjectID) {
        deviceTokens = DeviceController.watchDeviceChanges(
            device,
            onVolumeChange: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    let v = DeviceController.volume(of: self.currentOutput)
                    if v != self.mainVolume { self.mainVolume = v }
                    let m = DeviceController.isMuted(self.currentOutput)
                    if m != self.mainMuted { self.mainMuted = m }
                }
            },
            onTopologyChange: { [weak self] in
                Task { @MainActor in
                    self?.scheduleCoalescedRebuild(after: 0.15)
                }
            }
        )
    }

    private func makeCommonTimer(interval: TimeInterval, handler: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            Task { @MainActor in
                handler()
            }
        }
        // .common mode keeps meters, polling, and TCC watchdog running during active Slider drags & menus.
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func retimeTimers() {
        let activeUI = popoverOpen || externalWatchers > 0
        let desiredPoll: TimeInterval? = activeUI ? 1.0 : (engine.isRunning ? 3.0 : nil)
        if desiredPoll != pollIntervalCurrent {
            pollTimer?.invalidate()
            pollIntervalCurrent = desiredPoll
            if let desiredPoll {
                pollTimer = makeCommonTimer(interval: desiredPoll) { [weak self] in
                    self?.refresh()
                }
            } else {
                pollTimer = nil
            }
        }

        let needMeters = popoverOpen && engine.isRunning
        if needMeters && meterTimer == nil {
            meterTimer = makeCommonTimer(interval: 0.05) { [weak self] in
                self?.pollPeaks()
            }
        } else if !needMeters && meterTimer != nil {
            meterTimer?.invalidate()
            meterTimer = nil
            clearPeaksIfNeeded()
        }

        let confirmedGranted = engine.sessionSawAudio || TapEngine.hasScreenCapturePermission()
        let needWatchdog = engine.isRunning && !confirmedGranted
        if needWatchdog && watchdogTimer == nil {
            watchdogTimer = makeCommonTimer(interval: 0.5) { [weak self] in
                self?.tickWatchdog()
            }
        } else if !needWatchdog && watchdogTimer != nil {
            watchdogTimer?.invalidate()
            watchdogTimer = nil
        }
        if engine.isRunning && confirmedGranted {
            silentSinceUptime = nil
            if permissionStatus != .granted {
                permissionStatus = .granted
            }
        }
    }

    private func pollPeaks() {
        let levels = engine.peakLevels()
        var updated = rows
        var changed = false
        for i in updated.indices {
            let incoming = levels[updated[i].id] ?? 0
            let decayed = max(incoming, updated[i].peak * 0.72)
            let clamped: Float = decayed < 0.005 ? 0 : min(decayed, 1.0)
            if clamped != updated[i].peak {
                updated[i].peak = clamped
                changed = true
            }
        }
        if changed {
            rows = updated
        }
    }

    private func clearPeaksIfNeeded() {
        if rows.contains(where: { $0.peak > 0 }) {
            var updated = rows
            for i in updated.indices { updated[i].peak = 0 }
            rows = updated
        }
    }

    private func tickWatchdog() {
        let hostValid = TapEngine.verifyHostUsageDescription()
        let activeTaps = engine.currentSpecs.count
        // Probe matches DSPMixer's raw pre-gain signal detection, including muted tapped apps.
        let anyPlaying = rows.contains { row in
            (row.needsTap || bassBoost > 0.001) && row.app.isPlaying
        }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        if anyPlaying && !engine.sessionSawAudio {
            if silentSinceUptime == nil { silentSinceUptime = nowUptime }
        } else {
            silentSinceUptime = nil
        }
        let elapsed = silentSinceUptime.map { max(0, nowUptime - $0) } ?? 0

        let decision = MixerReducer.evaluateWatchdog(
            hostPlistValid: hostValid,
            activeTapsCount: activeTaps,
            sessionSawAudio: engine.sessionSawAudio,
            screenCaptureGranted: TapEngine.hasScreenCapturePermission(),
            anyTappedAppPlayingWithPositiveGain: anyPlaying,
            silentElapsed: elapsed,
            threshold: 8.0
        )
        switch decision {
        case .allow:
            break
        case .keepChecking(let status):
            if permissionStatus != status {
                permissionStatus = status
            }
        case .teardown(let status):
            engine.teardownAll()
            secondaryRateTokens.removeAll()
            permissionStatus = status
            silentSinceUptime = nil
            clearPeaksIfNeeded()
            retimeTimers()
        }
    }

    // MARK: - Writes

    func setMainVolume(_ value: Float) {
        guard currentOutput != 0 else { return }
        let clamped = max(0, min(value.isFinite ? value : 0, 1))
        DeviceController.setVolume(clamped, on: currentOutput)
        mainVolume = clamped
        if clamped > 0 && mainMuted {
            mainMuted = false
            DeviceController.setMuted(false, on: currentOutput)
        }
    }

    func setMainMuted(_ muted: Bool) {
        guard currentOutput != 0 else { return }
        mainMuted = muted
        DeviceController.setMuted(muted, on: currentOutput)
    }

    func toggleMainMute() {
        setMainMuted(!mainMuted)
    }

    func setBassBoost(_ value: Float) {
        guard let uid = currentOutputUID else { return }
        let clamped = max(0, min(value.isFinite ? value : 0, 1.0))
        if clamped > 0.001 {
            lastNonZeroBass = clamped
        }
        bassBoost = clamped
        store.setBassBoost(clamped, for: uid)

        if permissionStatus == .deniedOrSilent && clamped > 0.001 {
            permissionStatus = .unknown
            silentSinceUptime = nil
            engine.resetPermissionProbe()
        }

        if clamped > 0.001 {
            unitySettleWork?.cancel()
            coalesceRebuildWork?.cancel()
            // Fast path: update atomic target live only if the global remainder tap is already active.
            let hasGlobalTap = engine.currentSpecs.contains {
                $0.key == TapEngine.globalRemainderKey && $0.targetOutputUID == uid
            }
            if hasGlobalTap && engine.setBassBoost(clamped, for: uid) {
                return
            }
            syncEngine()
            retimeTimers()
        } else {
            _ = engine.setBassBoost(0, for: uid)
            scheduleUnitySettle(after: 0.4)
        }
    }

    func toggleBassBoost() {
        if bassBoost > 0.001 {
            setBassBoost(0)
        } else {
            setBassBoost(max(0.05, lastNonZeroBass))
        }
    }

    func selectOutput(_ device: OutputDevice) {
        DeviceController.setDefaultOutput(device.id)
        refresh(preserveOrder: popoverOpen)
    }

    @discardableResult
    func selectOutput(uid: String) -> Bool {
        guard let device = outputs.first(where: { $0.uid == uid }) else { return false }
        selectOutput(device)
        return true
    }

    @discardableResult
    func setSlider(_ value: Float, for key: String) -> Bool {
        guard let updated = MixerReducer.setSlider(value, for: key, rows: &rows, store: store) else {
            return false
        }
        applyRowChange(updated)
        return true
    }

    @discardableResult
    func setMuted(_ muted: Bool, for key: String) -> Bool {
        guard let updated = MixerReducer.setMuted(muted, for: key, rows: &rows, store: store) else {
            return false
        }
        applyRowChange(updated)
        return true
    }

    func toggleMute(for key: String) {
        guard let row = rows.first(where: { $0.id == key }) else { return }
        setMuted(!row.muted, for: key)
    }

    @discardableResult
    func setTargetOutput(uid: String?, for key: String) -> Bool {
        if let uid, !uid.isEmpty, !outputs.contains(where: { $0.uid == uid }) {
            return false
        }
        guard MixerReducer.setTargetOutput(
            uid,
            defaultOutputUID: currentOutputUID,
            for: key,
            rows: &rows,
            store: store
        ) != nil else {
            return false
        }
        unitySettleWork?.cancel()
        if permissionStatus == .deniedOrSilent {
            permissionStatus = .unknown
            silentSinceUptime = nil
            engine.resetPermissionProbe()
        }
        syncEngine()
        retimeTimers()
        return true
    }

    func setBoostEnabled(_ enabled: Bool) {
        boostEnabled = enabled
        store.boostEnabled = enabled
        if !enabled {
            store.clampAllSliders(maxValue: VolumeCurve.unitySlider)
            var updated = rows
            var changed = false
            for i in updated.indices where updated[i].sliderValue > VolumeCurve.unitySlider {
                updated[i].sliderValue = VolumeCurve.unitySlider
                changed = true
            }
            if changed {
                rows = updated
                if !isPermissionBlocked {
                    syncEngine()
                }
                retimeTimers()
            }
        }
    }

    func resetApps() {
        coalesceRebuildWork?.cancel()
        unitySettleWork?.cancel()
        MixerReducer.resetAll(rows: &rows, store: store)
        if bassBoost <= 0.001 {
            engine.teardownAll()
            secondaryRateTokens.removeAll()
            silentSinceUptime = nil
            if permissionStatus == .deniedOrSilent || permissionStatus == .checking || permissionStatus == .granted {
                permissionStatus = TapEngine.verifyHostUsageDescription() ? .unknown : .missingUsageDescription
            }
        } else {
            syncEngine()
        }
        retimeTimers()
    }

    func resetAll() {
        coalesceRebuildWork?.cancel()
        unitySettleWork?.cancel()
        MixerReducer.resetAll(rows: &rows, store: store)
        store.forgetAllBass()
        bassBoost = 0
        lastNonZeroBass = 0.5
        engine.teardownAll()
        secondaryRateTokens.removeAll()
        silentSinceUptime = nil
        if permissionStatus == .deniedOrSilent || permissionStatus == .checking || permissionStatus == .granted {
            permissionStatus = TapEngine.verifyHostUsageDescription() ? .unknown : .missingUsageDescription
        }
        retimeTimers()
    }

    // MARK: - Engine Sync (Leading-Edge Tap + 400ms Unity Settle)

    private func applyRowChange(_ row: AppMixerRow) {
        let gain = row.linearGain(maxBoost: maxSlider)
        if permissionStatus == .deniedOrSilent {
            permissionStatus = .unknown
            silentSinceUptime = nil
            engine.resetPermissionProbe()
        }

        if row.needsTap {
            unitySettleWork?.cancel()
            if engine.setGain(gain, for: row.id) {
                return
            }
            syncEngine()
            retimeTimers()
        } else {
            _ = engine.setGain(1.0, for: row.id)
            scheduleUnitySettle(after: 0.4)
        }
    }

    private func scheduleUnitySettle(after delay: TimeInterval) {
        unitySettleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, !self.isPermissionBlocked else { return }
                self.syncEngine()
                self.retimeTimers()
            }
        }
        unitySettleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleCoalescedRebuild(after delay: TimeInterval) {
        coalesceRebuildWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, !self.isPermissionBlocked else { return }
                self.syncEngine()
                self.retimeTimers()
            }
        }
        coalesceRebuildWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func syncEngine() {
        let availableUIDs = Set(outputs.map(\.uid))
        let desired = MixerReducer.desiredTapSpecs(
            rows: rows,
            defaultOutputUID: currentOutputUID,
            availableOutputUIDs: availableUIDs,
            maxBoost: maxSlider
        )
        var bassLevels: [String: Float] = [:]
        let globalBassUID: String?
        if let uid = currentOutputUID, bassBoost > 0.001 {
            bassLevels[uid] = bassBoost
            globalBassUID = uid
        } else {
            globalBassUID = nil
        }
        let allowed = engine.apply(desired, globalBassOutputUID: globalBassUID, bassLevelsByOutput: bassLevels)
        if !allowed {
            permissionStatus = .missingUsageDescription
            secondaryRateTokens.removeAll()
        } else {
            updateSecondaryRateListeners(for: engine.currentSpecs)
        }
    }

    private func updateSecondaryRateListeners(for specs: [TapSpec]) {
        var secondaryUIDs = Set(specs.map(\.targetOutputUID))
        if let currentUID = currentOutputUID {
            secondaryUIDs.remove(currentUID)
        }
        let outputsByUID = Dictionary(outputs.map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first })
        for uid in Array(secondaryRateTokens.keys) {
            guard secondaryUIDs.contains(uid),
                  let device = outputsByUID[uid],
                  secondaryRateTokens[uid]?.deviceID == device.id else {
                secondaryRateTokens.removeValue(forKey: uid)
                continue
            }
        }
        for uid in secondaryUIDs where secondaryRateTokens[uid] == nil {
            guard let device = outputsByUID[uid] else { continue }
            if let token = DeviceController.watchSampleRate(device.id, onChange: { [weak self] in
                Task { @MainActor in
                    self?.scheduleCoalescedRebuild(after: 0.15)
                }
            }) {
                secondaryRateTokens[uid] = (deviceID: device.id, token: token)
            }
        }
    }

    // MARK: - Control Snapshot

    func controlSnapshot() -> ControlSnapshot {
        let appItems = rows.map { row in
            ControlSnapshot.App(
                bundleId: row.id,
                name: row.app.name,
                level: Int((row.sliderValue * 100).rounded()),
                muted: row.muted,
                outputUid: row.targetOutputUID
            )
        }
        let deviceItems = outputs.map { device in
            ControlSnapshot.Device(
                uid: device.uid,
                name: device.name,
                current: device.id == currentOutput,
                hasVolume: device.hasVolume
            )
        }
        return ControlSnapshot(
            apps: appItems,
            devices: deviceItems,
            mainVolume: mainVolume.map { Int(($0 * 100).rounded()) },
            mainMuted: mainMuted,
            bassBoost: Int((bassBoost * 100).rounded()),
            permissionStatus: permissionStatus,
            boostEnabled: boostEnabled
        )
    }
}
