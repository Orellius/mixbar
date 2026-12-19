import CoreAudio
import Foundation

public let kSystemAudioObject = AudioObjectID(kAudioObjectSystemObject)

public enum AudioObjectHelper {
    public static func address(
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    public static func has(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> Bool {
        var addr = address(selector, scope, element)
        return AudioObjectHasProperty(object, &addr)
    }

    public static func ids(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID] {
        var addr = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else { return [] }
        var out = [AudioObjectID](repeating: 0, count: count)
        let status = out.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, base)
        }
        guard status == noErr else { return [] }
        let actualCount = min(count, Int(size) / MemoryLayout<AudioObjectID>.size)
        return Array(out.prefix(actualCount))
    }

    public static func string(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> String? {
        var addr = address(selector, scope)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, UnsafeMutableRawPointer(ptr))
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    public static func value<T>(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        default fallback: T
    ) -> T? {
        var addr = address(selector, scope, element)
        guard AudioObjectHasProperty(object, &addr) else { return nil }
        var size = UInt32(MemoryLayout<T>.size)
        var out = fallback
        let status = withUnsafeMutablePointer(to: &out) { ptr in
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, UnsafeMutableRawPointer(ptr))
        }
        return status == noErr ? out : nil
    }

    @discardableResult
    public static func setValue<T>(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        _ newValue: T
    ) -> Bool {
        var addr = address(selector, scope, element)
        var value = newValue
        let size = UInt32(MemoryLayout<T>.size)
        return withUnsafePointer(to: &value) { ptr in
            AudioObjectSetPropertyData(object, &addr, 0, nil, size, UnsafeRawPointer(ptr)) == noErr
        }
    }

    public static func channelCount(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        bufferChannelCounts(device, scope: scope).reduce(0, +)
    }

    public static func isSettable(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> Bool {
        var addr = address(selector, scope, element)
        guard AudioObjectHasProperty(object, &addr) else { return false }
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(object, &addr, &settable)
        return status == noErr && settable.boolValue
    }

    /// Returns per-buffer channel counts for a device's stream configuration.
    public static func bufferChannelCounts(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> [Int] {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else {
            return []
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else {
            return []
        }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.map { Int($0.mNumberChannels) }
    }

    public static func streamFormat(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> AudioStreamBasicDescription? {
        var addr = address(kAudioDevicePropertyStreamFormat, scope)
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var format = AudioStreamBasicDescription()
        let status = withUnsafeMutablePointer(to: &format) { ptr in
            AudioObjectGetPropertyData(device, &addr, 0, nil, &size, UnsafeMutableRawPointer(ptr))
        }
        return status == noErr ? format : nil
    }

    public static func tapFormat(_ tap: AudioObjectID) -> AudioStreamBasicDescription? {
        var addr = address(kAudioTapPropertyFormat)
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var format = AudioStreamBasicDescription()
        let status = withUnsafeMutablePointer(to: &format) { ptr in
            AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, UnsafeMutableRawPointer(ptr))
        }
        return status == noErr ? format : nil
    }

    public static func setTapDescription(_ tap: AudioObjectID, description: CATapDescription) -> Bool {
        var addr = address(kAudioTapPropertyDescription)
        var ref: Unmanaged<CATapDescription>? = Unmanaged.passUnretained(description)
        let size = UInt32(MemoryLayout<Unmanaged<CATapDescription>?>.size)
        return withUnsafePointer(to: &ref) { ptr in
            AudioObjectSetPropertyData(tap, &addr, 0, nil, size, UnsafeRawPointer(ptr)) == noErr
        }
    }

    /// Registers a property listener firing on `DispatchQueue.main`.
    /// Retain the returned token for the lifetime of the listener.
    public static func listen(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        _ handler: @escaping @Sendable () -> Void
    ) -> ListenerToken? {
        var addr = address(selector, scope, element)
        guard AudioObjectHasProperty(object, &addr) else { return nil }
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        guard AudioObjectAddPropertyListenerBlock(object, &addr, DispatchQueue.main, block) == noErr else {
            return nil
        }
        return ListenerToken(object: object, address: addr, block: block)
    }
}

public final class ListenerToken: @unchecked Sendable {
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let block: AudioObjectPropertyListenerBlock

    public init(
        object: AudioObjectID,
        address: AudioObjectPropertyAddress,
        block: @escaping AudioObjectPropertyListenerBlock
    ) {
        self.object = object
        self.address = address
        self.block = block
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(object, &address, DispatchQueue.main, block)
    }
}
