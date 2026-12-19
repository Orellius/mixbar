import Foundation

public protocol LevelBackingStore: AnyObject {
    func floatDictionary(forKey key: String) -> [String: Float]
    func setFloatDictionary(_ value: [String: Float], forKey key: String)
    func boolDictionary(forKey key: String) -> [String: Bool]
    func setBoolDictionary(_ value: [String: Bool], forKey key: String)
    func stringDictionary(forKey key: String) -> [String: String]
    func setStringDictionary(_ value: [String: String], forKey key: String)
    func bool(forKey key: String) -> Bool
    func setBool(_ value: Bool, forKey key: String)
    func removeObject(forKey key: String)
}

public final class InMemoryBackingStore: LevelBackingStore {
    private var floats: [String: [String: Float]] = [:]
    private var boolDicts: [String: [String: Bool]] = [:]
    private var strings: [String: [String: String]] = [:]
    private var flags: [String: Bool] = [:]

    public init() {}

    public func floatDictionary(forKey key: String) -> [String: Float] { floats[key] ?? [:] }
    public func setFloatDictionary(_ value: [String: Float], forKey key: String) { floats[key] = value }
    public func boolDictionary(forKey key: String) -> [String: Bool] { boolDicts[key] ?? [:] }
    public func setBoolDictionary(_ value: [String: Bool], forKey key: String) { boolDicts[key] = value }
    public func stringDictionary(forKey key: String) -> [String: String] { strings[key] ?? [:] }
    public func setStringDictionary(_ value: [String: String], forKey key: String) { strings[key] = value }
    public func bool(forKey key: String) -> Bool { flags[key] ?? false }
    public func setBool(_ value: Bool, forKey key: String) { flags[key] = value }
    public func removeObject(forKey key: String) {
        floats.removeValue(forKey: key)
        boolDicts.removeValue(forKey: key)
        strings.removeValue(forKey: key)
        flags.removeValue(forKey: key)
    }
}

public final class UserDefaultsBackingStore: LevelBackingStore {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func floatDictionary(forKey key: String) -> [String: Float] {
        (defaults.dictionary(forKey: key) as? [String: Double] ?? [:]).mapValues { Float($0) }
    }

    public func setFloatDictionary(_ value: [String: Float], forKey key: String) {
        defaults.set(value.mapValues { Double($0) }, forKey: key)
    }

    public func boolDictionary(forKey key: String) -> [String: Bool] {
        defaults.dictionary(forKey: key) as? [String: Bool] ?? [:]
    }

    public func setBoolDictionary(_ value: [String: Bool], forKey key: String) {
        defaults.set(value, forKey: key)
    }

    public func stringDictionary(forKey key: String) -> [String: String] {
        defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    public func setStringDictionary(_ value: [String: String], forKey key: String) {
        defaults.set(value, forKey: key)
    }

    public func bool(forKey key: String) -> Bool {
        defaults.bool(forKey: key)
    }

    public func setBool(_ value: Bool, forKey key: String) {
        defaults.set(value, forKey: key)
    }

    public func removeObject(forKey key: String) {
        defaults.removeObject(forKey: key)
    }
}

/// Persists per-app slider positions, mute flags, custom output UIDs, and global boost mode.
/// Entries left at default (`1.0` unmuted, default output) are evicted so an empty store means
/// the mixer stays completely out of the audio path.
public final class LevelStore {
    private static let slidersKey = "appSliders"
    private static let mutesKey = "appMutes"
    private static let outputsKey = "appOutputs"
    private static let bassKey = "bassByDevice"
    private static let boostKey = "boostEnabled"

    private let backing: LevelBackingStore

    public init(backing: LevelBackingStore = UserDefaultsBackingStore()) {
        self.backing = backing
    }

    public var boostEnabled: Bool {
        get { backing.bool(forKey: Self.boostKey) }
        set { backing.setBool(newValue, forKey: Self.boostKey) }
    }

    public var maxSlider: Float {
        boostEnabled ? VolumeCurve.maxBoostSlider : VolumeCurve.unitySlider
    }

    public func slider(for bundleID: String) -> Float {
        let raw = backing.floatDictionary(forKey: Self.slidersKey)[bundleID] ?? VolumeCurve.unitySlider
        return max(0, min(raw, VolumeCurve.maxBoostSlider))
    }

    public func setSlider(_ value: Float, for bundleID: String) {
        var current = backing.floatDictionary(forKey: Self.slidersKey)
        let clamped = max(0, min(value.isFinite ? value : VolumeCurve.unitySlider, VolumeCurve.maxBoostSlider))
        if abs(clamped - VolumeCurve.unitySlider) < 0.001 {
            current.removeValue(forKey: bundleID)
        } else {
            current[bundleID] = clamped
        }
        backing.setFloatDictionary(current, forKey: Self.slidersKey)
    }

    public func isMuted(_ bundleID: String) -> Bool {
        backing.boolDictionary(forKey: Self.mutesKey)[bundleID] ?? false
    }

    public func setMuted(_ muted: Bool, for bundleID: String) {
        var current = backing.boolDictionary(forKey: Self.mutesKey)
        if muted {
            current[bundleID] = true
        } else {
            current.removeValue(forKey: bundleID)
        }
        backing.setBoolDictionary(current, forKey: Self.mutesKey)
    }

    public func outputUID(for bundleID: String) -> String? {
        backing.stringDictionary(forKey: Self.outputsKey)[bundleID]
    }

    public func setOutputUID(_ uid: String?, for bundleID: String) {
        var current = backing.stringDictionary(forKey: Self.outputsKey)
        if let uid, !uid.isEmpty {
            current[bundleID] = uid
        } else {
            current.removeValue(forKey: bundleID)
        }
        backing.setStringDictionary(current, forKey: Self.outputsKey)
    }

    public func isControlled(_ bundleID: String) -> Bool {
        isMuted(bundleID)
            || abs(slider(for: bundleID) - VolumeCurve.unitySlider) >= 0.001
            || outputUID(for: bundleID) != nil
    }

    public func forget(_ bundleID: String) {
        setSlider(VolumeCurve.unitySlider, for: bundleID)
        setMuted(false, for: bundleID)
        setOutputUID(nil, for: bundleID)
    }

    public func forgetAllApps() {
        backing.removeObject(forKey: Self.slidersKey)
        backing.removeObject(forKey: Self.mutesKey)
        backing.removeObject(forKey: Self.outputsKey)
    }

    public func clampAllSliders(maxValue: Float) {
        let cap = max(0, maxValue.isFinite ? maxValue : VolumeCurve.unitySlider)
        var current = backing.floatDictionary(forKey: Self.slidersKey)
        var changed = false
        for (bundleID, value) in current where value > cap {
            if abs(cap - VolumeCurve.unitySlider) < 0.001 {
                current.removeValue(forKey: bundleID)
            } else {
                current[bundleID] = cap
            }
            changed = true
        }
        if changed {
            backing.setFloatDictionary(current, forKey: Self.slidersKey)
        }
    }

    public func bassBoost(for outputUID: String) -> Float {
        let raw = backing.floatDictionary(forKey: Self.bassKey)[outputUID] ?? 0
        return max(0, min(raw.isFinite ? raw : 0, 1.0))
    }

    public func setBassBoost(_ value: Float, for outputUID: String) {
        guard !outputUID.isEmpty else { return }
        var current = backing.floatDictionary(forKey: Self.bassKey)
        let clamped = max(0, min(value.isFinite ? value : 0, 1.0))
        if clamped < 0.001 {
            current.removeValue(forKey: outputUID)
        } else {
            current[outputUID] = clamped
        }
        backing.setFloatDictionary(current, forKey: Self.bassKey)
    }

    public func forgetAllBass() {
        backing.removeObject(forKey: Self.bassKey)
    }

    public var storedSliders: [String: Float] { backing.floatDictionary(forKey: Self.slidersKey) }
    public var storedMutes: [String: Bool] { backing.boolDictionary(forKey: Self.mutesKey) }
    public var storedOutputs: [String: String] { backing.stringDictionary(forKey: Self.outputsKey) }
    public var storedBass: [String: Float] { backing.floatDictionary(forKey: Self.bassKey) }
}
