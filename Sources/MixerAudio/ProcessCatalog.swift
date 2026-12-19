import AppKit
import CoreAudio
import Darwin
import Foundation
import MixerCore

public struct ProcessSnapshot: Sendable {
    public let apps: [AudioAppInfo]
    public let icons: [String: NSImage]
}

public enum ProcessCatalog {
    private static let helperMarkers = [".helper", ".Helper", ".AudioService", "plugincontainer", ".xpc"]
    private static let webKitPrefixes = [
        "com.apple.WebKit.GPU",
        "com.apple.WebKit.WebContent",
        "com.apple.WebKit.Networking"
    ]

    @MainActor
    public static func current() -> ProcessSnapshot {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        var grouped: [String: (name: String, icon: NSImage?, objects: [UInt32], playing: Bool)] = [:]

        for objectID in AudioObjectHelper.ids(kSystemAudioObject, kAudioHardwarePropertyProcessObjectList) {
            guard let pid = AudioObjectHelper.value(objectID, kAudioProcessPropertyPID, default: pid_t(0)),
                  pid > 0,
                  pid != selfPID else { continue }

            let isPlaying = (AudioObjectHelper.value(objectID, kAudioProcessPropertyIsRunningOutput, default: UInt32(0)) ?? 0) == 1
            let rawBundleID = AudioObjectHelper.string(objectID, kAudioProcessPropertyBundleID)
            guard let owner = resolveOwner(ofPID: pid, bundleID: rawBundleID) else { continue }

            var entry = grouped[owner.key] ?? (owner.name, owner.icon, [], false)
            entry.objects.append(objectID)
            entry.playing = entry.playing || isPlaying
            grouped[owner.key] = entry
        }

        let apps = grouped.map { key, value in
            AudioAppInfo(id: key, name: value.name, processObjects: value.objects, isPlaying: value.playing)
        }
        var icons: [String: NSImage] = [:]
        for (key, value) in grouped {
            if let icon = value.icon {
                icons[key] = icon
            }
        }
        return ProcessSnapshot(apps: apps, icons: icons)
    }

    /// Translates MixBar's own PID to its CoreAudio process object ID.
    /// Any global tap MUST exclude this object to prevent audio feedback loops.
    public static func selfProcessObject() -> AudioObjectID? {
        var pid = ProcessInfo.processInfo.processIdentifier
        var addr = AudioObjectHelper.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var objectID = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            kSystemAudioObject,
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &size,
            &objectID
        )
        return (status == noErr && objectID != 0) ? objectID : nil
    }

    private struct Owner {
        let key: String
        let name: String
        let icon: NSImage?
    }

    private static func resolveOwner(ofPID pid: pid_t, bundleID: String?) -> Owner? {
        // WebKit GPU/WebContent helpers are parented to launchd (PID 1). Map them to Safari when running.
        if let bundleID, webKitPrefixes.contains(where: { bundleID.hasPrefix($0) }),
           let safari = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").first {
            return Owner(key: "com.apple.Safari", name: displayName(of: safari), icon: safari.icon)
        }

        var current = pid
        var helperFallback: Owner?

        for _ in 0..<8 {
            if let app = NSRunningApplication(processIdentifier: current), app.bundleURL != nil {
                let key = app.bundleIdentifier ?? "pid:\(current)"
                let candidate = Owner(key: key, name: displayName(of: app), icon: app.icon)
                if !isHelperBundleID(key) {
                    return candidate
                }
                if helperFallback == nil {
                    helperFallback = candidate
                }
            }
            guard let parent = parentPID(current), parent > 1 else { break }
            current = parent
        }

        if let base = bundleID.flatMap(baseBundleID),
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: base).first {
            return Owner(key: base, name: displayName(of: app), icon: app.icon)
        }

        if let helperFallback {
            return helperFallback
        }

        guard let bundleID, !bundleID.isEmpty else { return nil }
        return Owner(key: bundleID, name: bundleID, icon: nil)
    }

    private static func displayName(of app: NSRunningApplication) -> String {
        if let name = app.localizedName, !name.isEmpty { return name }
        if let url = app.bundleURL { return url.deletingPathExtension().lastPathComponent }
        return app.bundleIdentifier ?? "Unknown"
    }

    private static func isHelperBundleID(_ bundleID: String) -> Bool {
        baseBundleID(bundleID) != nil
    }

    private static func baseBundleID(_ bundleID: String) -> String? {
        for marker in helperMarkers {
            if let range = bundleID.range(of: marker), range.lowerBound != bundleID.startIndex {
                return String(bundleID[bundleID.startIndex..<range.lowerBound])
            }
        }
        return nil
    }

    private static func parentPID(_ pid: pid_t) -> pid_t? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        let parent = info.kp_eproc.e_ppid
        return parent > 0 ? parent : nil
    }
}
