import Foundation

public struct ControlSnapshot: Codable, Equatable, Sendable {
    public struct App: Codable, Equatable, Sendable {
        public let bundleId: String
        public let name: String
        public let level: Int
        public let muted: Bool
        public let outputUid: String?

        public init(bundleId: String, name: String, level: Int, muted: Bool, outputUid: String? = nil) {
            self.bundleId = bundleId
            self.name = name
            self.level = level
            self.muted = muted
            self.outputUid = outputUid
        }
    }

    public struct Device: Codable, Equatable, Sendable {
        public let uid: String
        public let name: String
        public let current: Bool
        public let hasVolume: Bool

        public init(uid: String, name: String, current: Bool, hasVolume: Bool) {
            self.uid = uid
            self.name = name
            self.current = current
            self.hasVolume = hasVolume
        }
    }

    public let apps: [App]
    public let devices: [Device]
    public let mainVolume: Int?
    public let mainMuted: Bool
    public let bassBoost: Int
    public let permissionStatus: PermissionStatus
    public let boostEnabled: Bool

    public init(
        apps: [App],
        devices: [Device],
        mainVolume: Int?,
        mainMuted: Bool,
        bassBoost: Int = 0,
        permissionStatus: PermissionStatus,
        boostEnabled: Bool
    ) {
        self.apps = apps
        self.devices = devices
        self.mainVolume = mainVolume
        self.mainMuted = mainMuted
        self.bassBoost = bassBoost
        self.permissionStatus = permissionStatus
        self.boostEnabled = boostEnabled
    }
}

public struct ControlReply: Encodable, Sendable {
    public let ok: Bool
    public let error: String?
    public let state: ControlSnapshot?

    public init(ok: Bool, error: String? = nil, state: ControlSnapshot? = nil) {
        self.ok = ok
        self.error = error
        self.state = state
    }
}

public struct ControlEvent: Encodable, Sendable {
    public let event: String
    public let state: ControlSnapshot

    public init(event: String = "state", state: ControlSnapshot) {
        self.event = event
        self.state = state
    }
}

public enum ControlCommand: Equatable, Sendable {
    case state
    case subscribe
    case setLevel(bundleId: String, slider: Float)
    case mute(bundleId: String, muted: Bool)
    case setAppDevice(bundleId: String, uid: String?)
    case setDevice(uid: String)
    case setMainVolume(level: Float)
    case setMainMute(muted: Bool)
    case setBassBoost(level: Float)
    case setBoost(enabled: Bool)
    case reset
}

public struct ControlParseError: Error, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}

public enum ControlProtocol {
    public static func parse(line: Data, boostEnabled: Bool) -> Result<ControlCommand, ControlParseError> {
        guard let object = try? JSONSerialization.jsonObject(with: line),
              let request = object as? [String: Any],
              let cmd = request["cmd"] as? String else {
            return .failure(ControlParseError("expected a JSON object with a cmd"))
        }

        let maxPercent = boostEnabled ? 150.0 : 100.0

        func parsePercent(max allowed: Double) -> Float? {
            guard let raw = request["level"] as? NSNumber else { return nil }
            // Reject booleans coerced to NSNumber.
            if CFGetTypeID(raw) == CFBooleanGetTypeID() { return nil }
            let value = raw.doubleValue
            guard value.isFinite, value >= 0, value <= allowed else { return nil }
            return Float(value / 100.0)
        }

        switch cmd {
        case "state":
            return .success(.state)
        case "subscribe":
            return .success(.subscribe)
        case "setLevel":
            guard let bundleId = request["bundleId"] as? String, !bundleId.isEmpty else {
                return .failure(ControlParseError("setLevel needs a bundleId"))
            }
            guard let value = parsePercent(max: maxPercent) else {
                return .failure(ControlParseError("level must be 0-\(Int(maxPercent))"))
            }
            return .success(.setLevel(bundleId: bundleId, slider: value))
        case "mute":
            guard let bundleId = request["bundleId"] as? String, !bundleId.isEmpty,
                  let muted = request["muted"] as? Bool else {
                return .failure(ControlParseError("mute needs a bundleId and muted"))
            }
            return .success(.mute(bundleId: bundleId, muted: muted))
        case "setAppDevice":
            guard let bundleId = request["bundleId"] as? String, !bundleId.isEmpty else {
                return .failure(ControlParseError("setAppDevice needs a bundleId"))
            }
            if request["uid"] == nil || request["uid"] is NSNull {
                return .success(.setAppDevice(bundleId: bundleId, uid: nil))
            }
            guard let uid = request["uid"] as? String else {
                return .failure(ControlParseError("setAppDevice uid must be a string or null"))
            }
            return .success(.setAppDevice(bundleId: bundleId, uid: uid.isEmpty ? nil : uid))
        case "setDevice":
            guard let uid = request["uid"] as? String, !uid.isEmpty else {
                return .failure(ControlParseError("setDevice needs a uid"))
            }
            return .success(.setDevice(uid: uid))
        case "setMainVolume":
            guard let value = parsePercent(max: 100.0) else {
                return .failure(ControlParseError("level must be 0-100"))
            }
            return .success(.setMainVolume(level: value))
        case "setMainMute":
            guard let muted = request["muted"] as? Bool else {
                return .failure(ControlParseError("setMainMute needs a boolean muted"))
            }
            return .success(.setMainMute(muted: muted))
        case "setBassBoost":
            guard let value = parsePercent(max: 100.0) else {
                return .failure(ControlParseError("level must be 0-100"))
            }
            return .success(.setBassBoost(level: value))
        case "setBoost":
            guard let enabled = request["enabled"] as? Bool else {
                return .failure(ControlParseError("setBoost needs a boolean enabled"))
            }
            return .success(.setBoost(enabled: enabled))
        case "reset":
            return .success(.reset)
        default:
            return .failure(ControlParseError("unknown cmd \(cmd)"))
        }
    }
}
