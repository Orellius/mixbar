import CoreAudio
import Foundation

/// Legacy four-char code `'vmvc'` still required for Bluetooth speakers and some built-in devices.
public let kVirtualMainVolumeSelector: AudioObjectPropertySelector = 0x766D_7663

public struct OutputDevice: Identifiable, Equatable, Sendable {
    public let id: AudioObjectID
    public let uid: String
    public let name: String
    public let transport: UInt32
    public let hasVolume: Bool

    public var symbol: String {
        if name.localizedCaseInsensitiveContains("headphone") || name.localizedCaseInsensitiveContains("airpods") {
            return "headphones"
        }
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return "hifispeaker.fill"
        case kAudioDeviceTransportTypeAirPlay:
            return "airplayaudio"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return "display"
        case kAudioDeviceTransportTypeUSB:
            return "hifispeaker.and.homepod"
        case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate:
            return "square.stack.3d.up"
        default:
            return "speaker.wave.2.fill"
        }
    }
}

public enum DeviceController {
    public static func outputs() -> [OutputDevice] {
        AudioObjectHelper.ids(kSystemAudioObject, kAudioHardwarePropertyDevices).compactMap { id in
            guard AudioObjectHelper.channelCount(id, scope: kAudioObjectPropertyScopeOutput) > 0 else { return nil }
            guard let uid = AudioObjectHelper.string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            guard !uid.hasPrefix(TapEngine.aggregateUIDPrefix) else { return nil }
            let name = AudioObjectHelper.string(id, kAudioObjectPropertyName) ?? uid
            let transport = AudioObjectHelper.value(id, kAudioDevicePropertyTransportType, default: UInt32(0)) ?? 0
            let hasVol = volume(of: id) != nil
            return OutputDevice(id: id, uid: uid, name: name, transport: transport, hasVolume: hasVol)
        }
    }

    public static var defaultOutput: AudioObjectID {
        AudioObjectHelper.value(kSystemAudioObject, kAudioHardwarePropertyDefaultOutputDevice, default: AudioObjectID(0)) ?? 0
    }

    public static func uid(of device: AudioObjectID) -> String? {
        guard device != 0 else { return nil }
        return AudioObjectHelper.string(device, kAudioDevicePropertyDeviceUID)
    }

    public static func deviceID(forUID uid: String) -> AudioObjectID? {
        guard !uid.isEmpty else { return nil }
        for id in AudioObjectHelper.ids(kSystemAudioObject, kAudioHardwarePropertyDevices) {
            guard let candidate = AudioObjectHelper.string(id, kAudioDevicePropertyDeviceUID),
                  !candidate.hasPrefix(TapEngine.aggregateUIDPrefix),
                  candidate == uid else {
                continue
            }
            return id
        }
        return nil
    }

    public static func nominalSampleRate(of device: AudioObjectID) -> Double? {
        guard device != 0,
              let rate = AudioObjectHelper.value(device, kAudioDevicePropertyNominalSampleRate, default: Float64(0)),
              rate.isFinite,
              rate > 0 else {
            return nil
        }
        return rate
    }

    public static func watchSampleRate(
        _ device: AudioObjectID,
        onChange: @escaping @Sendable () -> Void
    ) -> ListenerToken? {
        guard device != 0 else { return nil }
        return AudioObjectHelper.listen(device, kAudioDevicePropertyNominalSampleRate, handler: onChange)
    }

    public static func setDefaultOutput(_ device: AudioObjectID) {
        let global = kAudioObjectPropertyScopeGlobal
        AudioObjectHelper.setValue(kSystemAudioObject, kAudioHardwarePropertyDefaultOutputDevice, global, kAudioObjectPropertyElementMain, device)
        AudioObjectHelper.setValue(kSystemAudioObject, kAudioHardwarePropertyDefaultSystemOutputDevice, global, kAudioObjectPropertyElementMain, device)
    }

    public static func volume(of device: AudioObjectID) -> Float? {
        guard device != 0 else { return nil }
        let out = kAudioObjectPropertyScopeOutput
        if AudioObjectHelper.isSettable(device, kVirtualMainVolumeSelector, out),
           let v = AudioObjectHelper.value(device, kVirtualMainVolumeSelector, out, default: Float(0)) {
            return max(0, min(1, v))
        }
        if AudioObjectHelper.isSettable(device, kAudioDevicePropertyVolumeScalar, out),
           let v = AudioObjectHelper.value(device, kAudioDevicePropertyVolumeScalar, out, default: Float(0)) {
            return max(0, min(1, v))
        }
        let channels = settableChannelVolumes(device)
        guard !channels.isEmpty else { return nil }
        return max(0, min(1, channels.reduce(0, +) / Float(channels.count)))
    }

    public static func setVolume(_ value: Float, on device: AudioObjectID) {
        guard device != 0 else { return }
        let clamped = max(0, min(value.isFinite ? value : 0, 1))
        let out = kAudioObjectPropertyScopeOutput
        if AudioObjectHelper.isSettable(device, kVirtualMainVolumeSelector, out) {
            AudioObjectHelper.setValue(device, kVirtualMainVolumeSelector, out, kAudioObjectPropertyElementMain, clamped)
            return
        }
        if AudioObjectHelper.isSettable(device, kAudioDevicePropertyVolumeScalar, out) {
            AudioObjectHelper.setValue(device, kAudioDevicePropertyVolumeScalar, out, kAudioObjectPropertyElementMain, clamped)
            return
        }
        for element in outputElements(device) where AudioObjectHelper.isSettable(device, kAudioDevicePropertyVolumeScalar, out, element) {
            AudioObjectHelper.setValue(device, kAudioDevicePropertyVolumeScalar, out, element, clamped)
        }
    }

    public static func isMuted(_ device: AudioObjectID) -> Bool {
        guard device != 0 else { return false }
        let out = kAudioObjectPropertyScopeOutput
        if let main = AudioObjectHelper.value(device, kAudioDevicePropertyMute, out, default: UInt32(0)) {
            return main != 0
        }
        let elements = outputElements(device)
        guard !elements.isEmpty else { return false }
        let mutedFlags = elements.compactMap { elem in
            AudioObjectHelper.value(device, kAudioDevicePropertyMute, out, elem, default: UInt32(0)).map { $0 != 0 }
        }
        return !mutedFlags.isEmpty && mutedFlags.allSatisfy { $0 }
    }

    public static func setMuted(_ muted: Bool, on device: AudioObjectID) {
        guard device != 0 else { return }
        let out = kAudioObjectPropertyScopeOutput
        let val = UInt32(muted ? 1 : 0)
        if AudioObjectHelper.isSettable(device, kAudioDevicePropertyMute, out) {
            AudioObjectHelper.setValue(device, kAudioDevicePropertyMute, out, kAudioObjectPropertyElementMain, val)
            return
        }
        for element in outputElements(device) where AudioObjectHelper.isSettable(device, kAudioDevicePropertyMute, out, element) {
            AudioObjectHelper.setValue(device, kAudioDevicePropertyMute, out, element, val)
        }
    }

    public static func watchSystemChanges(onChange: @escaping @Sendable () -> Void) -> [ListenerToken] {
        [
            AudioObjectHelper.listen(kSystemAudioObject, kAudioHardwarePropertyDevices, handler: onChange),
            AudioObjectHelper.listen(kSystemAudioObject, kAudioHardwarePropertyDefaultOutputDevice, handler: onChange),
            AudioObjectHelper.listen(kSystemAudioObject, kAudioHardwarePropertyProcessObjectList, handler: onChange)
        ].compactMap { $0 }
    }

    public static func watchDeviceChanges(
        _ device: AudioObjectID,
        onVolumeChange: @escaping @Sendable () -> Void,
        onTopologyChange: @escaping @Sendable () -> Void
    ) -> [ListenerToken] {
        guard device != 0 else { return [] }
        let out = kAudioObjectPropertyScopeOutput
        var tokens: [ListenerToken?] = [
            AudioObjectHelper.listen(device, kVirtualMainVolumeSelector, out, handler: onVolumeChange),
            AudioObjectHelper.listen(device, kAudioDevicePropertyVolumeScalar, out, handler: onVolumeChange),
            AudioObjectHelper.listen(device, kAudioDevicePropertyMute, out, handler: onVolumeChange),
            AudioObjectHelper.listen(device, kAudioDevicePropertyNominalSampleRate, handler: onTopologyChange)
        ]
        for elem in outputElements(device) {
            tokens.append(AudioObjectHelper.listen(device, kAudioDevicePropertyVolumeScalar, out, elem, handler: onVolumeChange))
            tokens.append(AudioObjectHelper.listen(device, kAudioDevicePropertyMute, out, elem, handler: onVolumeChange))
        }
        return tokens.compactMap { $0 }
    }

    private static func outputElements(_ device: AudioObjectID) -> [AudioObjectPropertyElement] {
        let count = AudioObjectHelper.channelCount(device, scope: kAudioObjectPropertyScopeOutput)
        guard count > 0 else { return [] }
        return (1...UInt32(count)).map { $0 }
    }

    private static func settableChannelVolumes(_ device: AudioObjectID) -> [Float] {
        let out = kAudioObjectPropertyScopeOutput
        return outputElements(device).compactMap { elem in
            guard AudioObjectHelper.isSettable(device, kAudioDevicePropertyVolumeScalar, out, elem) else {
                return nil
            }
            return AudioObjectHelper.value(device, kAudioDevicePropertyVolumeScalar, out, elem, default: Float(0))
        }
    }
}

private extension AudioObjectHelper {
    static func listen(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        handler: @escaping @Sendable () -> Void
    ) -> ListenerToken? {
        listen(object, selector, scope, element, handler)
    }
}
