import Foundation

public enum PermissionStatus: String, Codable, Sendable, Equatable {
    case unknown
    case checking
    case granted
    case missingUsageDescription
    case deniedOrSilent
}

public struct AudioAppInfo: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let processObjects: [UInt32]
    public let isPlaying: Bool

    public init(id: String, name: String, processObjects: [UInt32], isPlaying: Bool) {
        self.id = id
        self.name = name
        self.processObjects = processObjects.sorted()
        self.isPlaying = isPlaying
    }
}

public struct AppMixerRow: Identifiable, Equatable, Sendable {
    public var app: AudioAppInfo
    public var sliderValue: Float
    public var muted: Bool
    public var targetOutputUID: String?
    public var peak: Float

    public var id: String { app.id }
    public var effectiveSlider: Float { muted ? 0 : sliderValue }

    public var needsTap: Bool {
        muted
            || abs(sliderValue - VolumeCurve.unitySlider) >= 0.001
            || targetOutputUID != nil
    }

    public func linearGain(maxBoost: Float) -> Float {
        VolumeCurve.sliderToGain(effectiveSlider, maxBoost: maxBoost)
    }

    public init(
        app: AudioAppInfo,
        sliderValue: Float,
        muted: Bool,
        targetOutputUID: String? = nil,
        peak: Float = 0
    ) {
        self.app = app
        self.sliderValue = sliderValue
        self.muted = muted
        self.targetOutputUID = targetOutputUID
        self.peak = peak
    }
}

public struct TapSpec: Equatable, Sendable {
    public let key: String
    public let processObjects: [UInt32]
    public let targetOutputUID: String
    public let linearGain: Float

    public init(key: String, processObjects: [UInt32], targetOutputUID: String, linearGain: Float) {
        self.key = key
        self.processObjects = processObjects.sorted()
        self.targetOutputUID = targetOutputUID
        self.linearGain = linearGain
    }
}

public struct TapProcessUpdate: Equatable, Sendable {
    public let key: String
    public let outputUID: String
    public let processObjects: [UInt32]

    public init(key: String, outputUID: String, processObjects: [UInt32]) {
        self.key = key
        self.outputUID = outputUID
        self.processObjects = processObjects.sorted()
    }
}

public enum TapDiff: Equatable, Sendable {
    case unchanged
    case updateGainsOnly
    case updateProcessesInPlace([TapProcessUpdate])
    case rebuildNeeded
}

public enum WatchdogDecision: Equatable, Sendable {
    case allow
    case teardown(PermissionStatus)
    case keepChecking(PermissionStatus)
}

/// Pure, deterministic state reducer enforcing all v2 mixer invariants.
public enum MixerReducer {
    /// Updates an app's slider and unmutes atomically when dragged above 0%.
    /// Eliminates the v1 bug where `row.muted` was cleared before checking `if row.muted`.
    @discardableResult
    public static func setSlider(
        _ value: Float,
        for key: String,
        rows: inout [AppMixerRow],
        store: LevelStore
    ) -> AppMixerRow? {
        guard let index = rows.firstIndex(where: { $0.id == key }) else { return nil }
        let clamped = max(0, min(value.isFinite ? value : 0, store.maxSlider))
        rows[index].sliderValue = clamped
        store.setSlider(clamped, for: key)

        if clamped > 0 && rows[index].muted {
            rows[index].muted = false
            store.setMuted(false, for: key)
        }
        return rows[index]
    }

    @discardableResult
    public static func setMuted(
        _ muted: Bool,
        for key: String,
        rows: inout [AppMixerRow],
        store: LevelStore
    ) -> AppMixerRow? {
        guard let index = rows.firstIndex(where: { $0.id == key }) else { return nil }
        rows[index].muted = muted
        store.setMuted(muted, for: key)
        return rows[index]
    }

    @discardableResult
    public static func setTargetOutput(
        _ outputUID: String?,
        defaultOutputUID: String?,
        for key: String,
        rows: inout [AppMixerRow],
        store: LevelStore
    ) -> AppMixerRow? {
        guard let index = rows.firstIndex(where: { $0.id == key }) else { return nil }
        // Selecting nil or the current default clears explicit routing.
        let normalized: String?
        if let uid = outputUID, !uid.isEmpty, uid != defaultOutputUID {
            normalized = uid
        } else {
            normalized = nil
        }
        rows[index].targetOutputUID = normalized
        store.setOutputUID(normalized, for: key)
        return rows[index]
    }

    public static func resetAll(rows: inout [AppMixerRow], store: LevelStore) {
        store.forgetAllApps()
        for index in rows.indices {
            rows[index].sliderValue = VolumeCurve.unitySlider
            rows[index].muted = false
            rows[index].targetOutputUID = nil
            rows[index].peak = 0
        }
    }

    /// Reconciles live CoreAudio apps with existing UI rows.
    /// When `preserveOrder` is true (popover visible), existing rows stay in place so sliders never
    /// jump under the pointer mid-drag, and newly discovered apps append alphabetically at the bottom.
    public static func reconcileRows(
        existing: [AppMixerRow],
        live: [AudioAppInfo],
        now: Date,
        lastPlaying: inout [String: Date],
        gracePeriod: TimeInterval = 20,
        preserveOrder: Bool,
        store: LevelStore
    ) -> [AppMixerRow] {
        for app in live where app.isPlaying {
            lastPlaying[app.id] = now
        }

        // Prune stale lastPlaying entries no longer live after gracePeriod.
        let liveIDs = Set(live.map(\.id))
        lastPlaying = lastPlaying.filter { id, date in
            liveIDs.contains(id) || now.timeIntervalSince(date) < gracePeriod
        }

        let maxSlider = store.maxSlider
        let eligible: [AudioAppInfo] = live.filter { app in
            let recentlyPlayed = lastPlaying[app.id].map { now.timeIntervalSince($0) < gracePeriod } ?? false
            return app.isPlaying || recentlyPlayed || store.isControlled(app.id)
        }

        let existingByID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })

        func makeRow(for app: AudioAppInfo) -> AppMixerRow {
            let savedSlider = min(store.slider(for: app.id), maxSlider)
            let savedMute = store.isMuted(app.id)
            let savedOutput = store.outputUID(for: app.id)
            let peak = existingByID[app.id]?.peak ?? 0
            return AppMixerRow(
                app: app,
                sliderValue: savedSlider,
                muted: savedMute,
                targetOutputUID: savedOutput,
                peak: peak
            )
        }

        if preserveOrder {
            let eligibleByID = Dictionary(uniqueKeysWithValues: eligible.map { ($0.id, $0) })
            var ordered: [AppMixerRow] = []
            var placed = Set<String>()
            for row in existing {
                if let app = eligibleByID[row.id] {
                    ordered.append(makeRow(for: app))
                    placed.insert(row.id)
                }
            }
            let newcomers = eligible
                .filter { !placed.contains($0.id) }
                .sorted { $0.name.lowercased() < $1.name.lowercased() }
            for app in newcomers {
                ordered.append(makeRow(for: app))
            }
            return ordered
        }

        return eligible
            .sorted { ($0.isPlaying ? 0 : 1, $0.name.lowercased()) < ($1.isPlaying ? 0 : 1, $1.name.lowercased()) }
            .map(makeRow(for:))
    }

    public static func desiredTapSpecs(
        rows: [AppMixerRow],
        defaultOutputUID: String?,
        availableOutputUIDs: Set<String>,
        maxBoost: Float
    ) -> [TapSpec] {
        rows.compactMap { row in
            guard row.needsTap, !row.app.processObjects.isEmpty else { return nil }
            let targetUID: String?
            if let pinned = row.targetOutputUID, availableOutputUIDs.contains(pinned) {
                targetUID = pinned
            } else {
                targetUID = defaultOutputUID
            }
            guard let resolvedUID = targetUID else { return nil }
            return TapSpec(
                key: row.id,
                processObjects: row.app.processObjects,
                targetOutputUID: resolvedUID,
                linearGain: row.linearGain(maxBoost: maxBoost)
            )
        }
    }

    /// Compares active taps with desired specs using `(key, targetOutputUID, sortedProcessObjects)`
    /// and optionally forces a rebuild when the live device sample rate changed by more than `1.0 Hz`.
    public static func diffTaps(
        current: [TapSpec],
        desired: [TapSpec],
        currentSampleRate: Double? = nil,
        desiredSampleRate: Double? = nil
    ) -> TapDiff {
        if current.isEmpty && desired.isEmpty {
            return .unchanged
        }
        if let curRate = currentSampleRate, let desRate = desiredSampleRate,
           curRate.isFinite, desRate.isFinite, curRate > 0, desRate > 0,
           abs(curRate - desRate) > 1.0 {
            return .rebuildNeeded
        }
        guard current.count == desired.count else {
            return .rebuildNeeded
        }
        let currentByKey = Dictionary(uniqueKeysWithValues: current.map { ($0.key, $0) })
        var processUpdates: [TapProcessUpdate] = []
        var gainsChanged = false

        for spec in desired {
            guard let existing = currentByKey[spec.key] else {
                return .rebuildNeeded
            }
            if existing.targetOutputUID != spec.targetOutputUID {
                return .rebuildNeeded
            }
            if existing.processObjects != spec.processObjects {
                processUpdates.append(
                    TapProcessUpdate(
                        key: spec.key,
                        outputUID: spec.targetOutputUID,
                        processObjects: spec.processObjects
                    )
                )
            }
            if abs(existing.linearGain - spec.linearGain) > 1e-6 {
                gainsChanged = true
            }
        }

        if !processUpdates.isEmpty {
            return .updateProcessesInPlace(processUpdates)
        }
        if gainsChanged {
            return .updateGainsOnly
        }
        return .unchanged
    }

    /// DMN decision table implementation for TCC and silent-tap safety.
    public static func evaluateWatchdog(
        hostPlistValid: Bool,
        activeTapsCount: Int,
        sessionSawAudio: Bool,
        screenCaptureGranted: Bool = false,
        anyTappedAppPlayingWithPositiveGain: Bool,
        silentElapsed: TimeInterval,
        threshold: TimeInterval = 2.0
    ) -> WatchdogDecision {
        if !hostPlistValid {
            return .teardown(.missingUsageDescription)
        }
        if activeTapsCount == 0 {
            return .allow
        }
        if sessionSawAudio || screenCaptureGranted {
            return .keepChecking(.granted)
        }
        if anyTappedAppPlayingWithPositiveGain && silentElapsed >= threshold {
            return .teardown(.deniedOrSilent)
        }
        if anyTappedAppPlayingWithPositiveGain {
            return .keepChecking(.checking)
        }
        return .keepChecking(.unknown)
    }
}
