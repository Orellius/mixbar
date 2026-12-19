import Foundation
import Testing
@testable import MixerCore

@Suite("ControlProtocol")
struct ControlProtocolTests {
    @Test("Parses valid commands including setMainMute, setAppDevice, setBoost, and reset")
    func parseValidCommands() throws {
        let muteData = Data(#"{"cmd":"setMainMute","muted":true}"#.utf8)
        #expect(try ControlProtocol.parse(line: muteData, boostEnabled: false).get() == .setMainMute(muted: true))

        let routeData = Data(#"{"cmd":"setAppDevice","bundleId":"com.apple.Music","uid":"headphones"}"#.utf8)
        #expect(
            try ControlProtocol.parse(line: routeData, boostEnabled: false).get()
                == .setAppDevice(bundleId: "com.apple.Music", uid: "headphones")
        )

        let clearRouteData = Data(#"{"cmd":"setAppDevice","bundleId":"com.apple.Music","uid":null}"#.utf8)
        #expect(
            try ControlProtocol.parse(line: clearRouteData, boostEnabled: false).get()
                == .setAppDevice(bundleId: "com.apple.Music", uid: nil)
        )

        let boostLevel = Data(#"{"cmd":"setLevel","bundleId":"com.apple.Music","level":140}"#.utf8)
        #expect(
            try ControlProtocol.parse(line: boostLevel, boostEnabled: true).get()
                == .setLevel(bundleId: "com.apple.Music", slider: 1.4)
        )

        let resetData = Data(#"{"cmd":"reset"}"#.utf8)
        #expect(try ControlProtocol.parse(line: resetData, boostEnabled: false).get() == .reset)
    }

    @Test("Rejects out-of-range levels and boolean levels without clamping")
    func rejectInvalidLevels() {
        let over100 = Data(#"{"cmd":"setLevel","bundleId":"app.a","level":120}"#.utf8)
        if case .failure = ControlProtocol.parse(line: over100, boostEnabled: false) {
            // expected
        } else {
            Issue.record("Expected failure for level > 100 when boost disabled")
        }

        let over150 = Data(#"{"cmd":"setLevel","bundleId":"app.a","level":160}"#.utf8)
        if case .failure = ControlProtocol.parse(line: over150, boostEnabled: true) {
            // expected
        } else {
            Issue.record("Expected failure for level > 150 even when boost enabled")
        }

        let boolLevel = Data(#"{"cmd":"setMainVolume","level":true}"#.utf8)
        if case .failure = ControlProtocol.parse(line: boolLevel, boostEnabled: false) {
            // expected
        } else {
            Issue.record("Expected failure for boolean level")
        }
    }

    @Test("Snapshot JSON encodes permissionStatus, boostEnabled, and nullable mainVolume")
    func snapshotEncoding() throws {
        let snap = ControlSnapshot(
            apps: [.init(bundleId: "com.hnc.Discord", name: "Discord", level: 70, muted: false, outputUid: nil)],
            devices: [.init(uid: "BuiltInSpeakerDevice", name: "Mac Studio Speakers", current: true, hasVolume: true)],
            mainVolume: nil,
            mainMuted: false,
            permissionStatus: .granted,
            boostEnabled: true
        )
        let data = try JSONEncoder().encode(snap)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["permissionStatus"] as? String == "granted")
        #expect(json["boostEnabled"] as? Bool == true)
        #expect(json["mainVolume"] == nil)
    }
}
