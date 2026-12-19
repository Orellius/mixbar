import CoreAudio
import Foundation
import MixerCore
import OSLog
import Synchronization

/// Manages private CoreAudio Process Taps grouped into one private aggregate per target output UID.
public final class TapEngine {
    public static let aggregateUIDPrefix = "com.orellius.mixbar.mixer."
    private static let embeddedMarkers = [
        "/Contents/Helpers/",
        "/Contents/Library/LoginItems/",
        "/Contents/Applications/"
    ]

    private let log = Logger(subsystem: "com.orellius.mixbar", category: "engine")
    private var aggregates: [String: DeviceAggregate] = [:]
    private var activeSpecs: [TapSpec] = []
    private let rawSawAudio: UnsafeMutablePointer<Atomic<Bool>>

    public init() {
        rawSawAudio = .allocate(capacity: 1)
        rawSawAudio.initialize(to: Atomic<Bool>(false))
    }

    deinit {
        teardownAll()
        rawSawAudio.deinitialize(count: 1)
        rawSawAudio.deallocate()
    }

    public var isRunning: Bool { !aggregates.isEmpty }
    public var currentSpecs: [TapSpec] { activeSpecs }
    public var sessionSawAudio: Bool { rawSawAudio.pointee.load(ordering: .relaxed) }

    public func resetPermissionProbe() {
        rawSawAudio.pointee.store(false, ordering: .relaxed)
    }

    /// Verifies that both the current bundle and any enclosing host `.app` bundle declare a
    /// non-empty `NSAudioCaptureUsageDescription`.
    public static func verifyHostUsageDescription() -> Bool {
        guard hasUsageDescription(in: Bundle.main) else { return false }
        var path = Bundle.main.bundleURL.standardizedFileURL.path
        while let markerRange = embeddedMarkers.compactMap({ path.range(of: $0, options: .backwards) }).max(by: { $0.lowerBound < $1.lowerBound }) {
            let hostPath = String(path[path.startIndex..<markerRange.lowerBound])
            guard let hostBundle = Bundle(path: hostPath), hasUsageDescription(in: hostBundle) else {
                return false
            }
            path = hostPath
        }
        return true
    }

    private static func hasUsageDescription(in bundle: Bundle) -> Bool {
        guard let desc = bundle.object(forInfoDictionaryKey: "NSAudioCaptureUsageDescription") as? String else {
            return false
        }
        return !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @discardableResult
    public func setGain(_ linearGain: Float, for key: String) -> Bool {
        var found = false
        for aggregate in aggregates.values {
            if aggregate.setGain(linearGain, for: key) {
                found = true
            }
        }
        if found {
            activeSpecs = activeSpecs.map { spec in
                guard spec.key == key else { return spec }
                return TapSpec(
                    key: spec.key,
                    processObjects: spec.processObjects,
                    targetOutputUID: spec.targetOutputUID,
                    linearGain: linearGain
                )
            }
        }
        return found
    }

    public func peakLevels() -> [String: Float] {
        var result: [String: Float] = [:]
        for aggregate in aggregates.values {
            for (key, peak) in aggregate.readAndResetPeaks() {
                result[key] = max(result[key] ?? 0, peak)
            }
        }
        return result
    }

    /// Reconciles running aggregates per `outputUID` so a change or failure on one output never
    /// glitches healthy aggregates on other outputs.
    @discardableResult
    public func apply(_ desired: [TapSpec]) -> Bool {
        guard !desired.isEmpty else {
            teardownAll()
            return true
        }
        guard Self.verifyHostUsageDescription() else {
            teardownAll()
            log.error("refusing to create taps: missing NSAudioCaptureUsageDescription in host bundle")
            return false
        }

        let wasEmpty = aggregates.isEmpty
        if wasEmpty {
            rawSawAudio.pointee.store(false, ordering: .relaxed)
        }

        let desiredByOutput = Dictionary(grouping: desired, by: \.targetOutputUID)

        // 1. Tear down aggregates whose output UIDs are no longer needed.
        for outputUID in Array(aggregates.keys) where desiredByOutput[outputUID] == nil {
            aggregates[outputUID]?.teardown()
            aggregates.removeValue(forKey: outputUID)
        }

        // 2. Diff and update each output aggregate independently.
        var builtSpecs: [TapSpec] = []
        for (outputUID, targetSpecs) in desiredByOutput.sorted(by: { $0.key < $1.key }) {
            if let existing = aggregates[outputUID] {
                let diff = MixerReducer.diffTaps(current: existing.specs, desired: targetSpecs)
                switch diff {
                case .unchanged:
                    builtSpecs.append(contentsOf: existing.specs)
                    continue
                case .updateGainsOnly:
                    for spec in targetSpecs {
                        _ = existing.setGain(spec.linearGain, for: spec.key)
                    }
                    builtSpecs.append(contentsOf: existing.specs)
                    continue
                case .updateProcessesInPlace(let updates):
                    var allUpdated = true
                    for update in updates {
                        if !existing.updateProcesses(for: update.key, processObjects: update.processObjects) {
                            allUpdated = false
                            break
                        }
                    }
                    if allUpdated {
                        for spec in targetSpecs {
                            _ = existing.setGain(spec.linearGain, for: spec.key)
                        }
                        builtSpecs.append(contentsOf: existing.specs)
                        continue
                    }
                case .rebuildNeeded:
                    break
                }

                // Rebuild only this output aggregate, preserving previous gains.
                var previousGains: [String: Float] = [:]
                for spec in existing.specs { previousGains[spec.key] = spec.linearGain }
                existing.teardown()
                aggregates.removeValue(forKey: outputUID)

                if let rebuilt = DeviceAggregate.build(
                    outputUID: outputUID,
                    specs: targetSpecs,
                    initialGains: previousGains,
                    rawSawAudio: rawSawAudio,
                    log: log
                ) {
                    aggregates[outputUID] = rebuilt
                    builtSpecs.append(contentsOf: rebuilt.specs)
                }
            } else {
                if let created = DeviceAggregate.build(
                    outputUID: outputUID,
                    specs: targetSpecs,
                    initialGains: [:],
                    rawSawAudio: rawSawAudio,
                    log: log
                ) {
                    aggregates[outputUID] = created
                    builtSpecs.append(contentsOf: created.specs)
                }
            }
        }

        activeSpecs = builtSpecs
        return true
    }

    public func teardownAll() {
        for aggregate in aggregates.values {
            aggregate.teardown()
        }
        aggregates.removeAll()
        activeSpecs = []
        rawSawAudio.pointee.store(false, ordering: .relaxed)
    }
}

// MARK: - Per-Output Private Aggregate

private final class RenderState: @unchecked Sendable {
    let tapCount: Int
    let rampFrames: Int
    let targetGains: UnsafeMutablePointer<Atomic<UInt32>>
    let peaks: UnsafeMutablePointer<Atomic<UInt32>>
    let currentGains: UnsafeMutablePointer<Float>
    let lastTargetGains: UnsafeMutablePointer<Float>
    let rampRemaining: UnsafeMutablePointer<Int>
    let peaksScratch: UnsafeMutablePointer<Float>
    let slices: UnsafeMutablePointer<TapStreamSlice>
    let sliceCount: Int
    let scratchTargets: UnsafeMutablePointer<Float>
    let scratchInputs: UnsafeMutablePointer<AudioBufferView>
    let scratchOutputs: UnsafeMutablePointer<AudioBufferView>
    let sentinelBuffer: UnsafeMutablePointer<Float>
    let maxInputBuffers: Int
    let maxOutputBuffers: Int
    let rawSawAudio: UnsafeMutablePointer<Atomic<Bool>>

    init(
        slicesArray: [TapStreamSlice],
        actualInputBufferCount: Int,
        initialTargetGains: [Float],
        initialCurrentGains: [Float],
        sampleRate: Double,
        rawSawAudio: UnsafeMutablePointer<Atomic<Bool>>
    ) {
        let count = max(1, initialTargetGains.count)
        self.tapCount = initialTargetGains.count
        self.rampFrames = max(1, Int(sampleRate * 0.005))
        self.sliceCount = slicesArray.count
        let maxSliceEnd = slicesArray.map { $0.bufferStart + $0.bufferCount }.max() ?? 0
        self.maxInputBuffers = max(16, maxSliceEnd, actualInputBufferCount)
        self.maxOutputBuffers = 16
        self.rawSawAudio = rawSawAudio

        self.targetGains = .allocate(capacity: count)
        self.peaks = .allocate(capacity: count)
        self.currentGains = .allocate(capacity: count)
        self.lastTargetGains = .allocate(capacity: count)
        self.rampRemaining = .allocate(capacity: count)
        self.peaksScratch = .allocate(capacity: count)
        self.scratchTargets = .allocate(capacity: count)
        self.slices = .allocate(capacity: max(1, slicesArray.count))
        self.scratchInputs = .allocate(capacity: maxInputBuffers)
        self.scratchOutputs = .allocate(capacity: maxOutputBuffers)
        self.sentinelBuffer = .allocate(capacity: 1)
        self.sentinelBuffer.initialize(to: 0)

        for i in 0..<count {
            let tg: Float = i < initialTargetGains.count ? initialTargetGains[i] : 1.0
            let cg: Float = i < initialCurrentGains.count ? initialCurrentGains[i] : tg
            self.targetGains.advanced(by: i).initialize(to: Atomic<UInt32>(tg.bitPattern))
            self.peaks.advanced(by: i).initialize(to: Atomic<UInt32>(Float(0).bitPattern))
            self.currentGains.advanced(by: i).initialize(to: cg)
            self.lastTargetGains.advanced(by: i).initialize(to: tg)
            self.rampRemaining.advanced(by: i).initialize(to: abs(cg - tg) > 1e-6 ? rampFrames : 0)
            self.peaksScratch.advanced(by: i).initialize(to: 0)
            self.scratchTargets.advanced(by: i).initialize(to: tg)
        }
        for i in 0..<slicesArray.count {
            self.slices.advanced(by: i).initialize(to: slicesArray[i])
        }
    }

    deinit {
        let count = max(1, tapCount)
        for i in 0..<count {
            targetGains.advanced(by: i).deinitialize(count: 1)
            peaks.advanced(by: i).deinitialize(count: 1)
        }
        targetGains.deallocate()
        peaks.deallocate()
        currentGains.deallocate()
        lastTargetGains.deallocate()
        rampRemaining.deallocate()
        peaksScratch.deallocate()
        scratchTargets.deallocate()
        slices.deallocate()
        scratchInputs.deallocate()
        scratchOutputs.deallocate()
        sentinelBuffer.deallocate()
    }

    func render(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>) {
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outList = UnsafeMutableAudioBufferListPointer(output)

        // Preserve 1:1 buffer indices with zero-frame sentinels so TapStreamSlice offsets never shift.
        let inCount = min(inList.count, maxInputBuffers)
        for i in 0..<inCount {
            let buf = inList[i]
            if let raw = buf.mData, buf.mNumberChannels > 0 {
                let ch = Int(buf.mNumberChannels)
                let frames = Int(buf.mDataByteSize) / (MemoryLayout<Float>.size * ch)
                scratchInputs[i] = AudioBufferView(
                    data: raw.assumingMemoryBound(to: Float.self),
                    channelCount: ch,
                    frameCount: frames
                )
            } else {
                scratchInputs[i] = AudioBufferView(data: sentinelBuffer, channelCount: 0, frameCount: 0)
            }
        }

        let outCount = min(outList.count, maxOutputBuffers)
        for i in 0..<outCount {
            let buf = outList[i]
            if let raw = buf.mData, buf.mNumberChannels > 0 {
                let ch = Int(buf.mNumberChannels)
                let frames = Int(buf.mDataByteSize) / (MemoryLayout<Float>.size * ch)
                scratchOutputs[i] = AudioBufferView(
                    data: raw.assumingMemoryBound(to: Float.self),
                    channelCount: ch,
                    frameCount: frames
                )
            } else {
                scratchOutputs[i] = AudioBufferView(data: sentinelBuffer, channelCount: 0, frameCount: 0)
            }
        }

        for i in 0..<tapCount {
            scratchTargets[i] = Float(bitPattern: targetGains[i].load(ordering: .relaxed))
            peaksScratch[i] = 0
        }

        let inBuf = UnsafeBufferPointer(start: scratchInputs, count: inCount)
        let outBuf = UnsafeBufferPointer(start: scratchOutputs, count: outCount)
        let sliceBuf = UnsafeBufferPointer(start: slices, count: sliceCount)
        let tgtBuf = UnsafeBufferPointer(start: scratchTargets, count: tapCount)

        let sawAudio = DSPMixer.mixRaw(
            inputs: inBuf,
            outputs: outBuf,
            slices: sliceBuf,
            currentGains: currentGains,
            targetGains: tgtBuf,
            peaks: peaksScratch,
            rampFrames: rampFrames,
            lastTargetGains: lastTargetGains,
            rampRemaining: rampRemaining
        )

        if sawAudio {
            rawSawAudio.pointee.store(true, ordering: .relaxed)
        }

        // CAS loop ensures a stale peak never overwrites a concurrent reset on the main thread.
        for i in 0..<tapCount {
            let candidate = peaksScratch[i]
            if candidate <= 0 { continue }
            var currentBits = peaks[i].load(ordering: .relaxed)
            while true {
                let currentVal = Float(bitPattern: currentBits)
                if candidate <= currentVal { break }
                let (exchanged, original) = peaks[i].compareExchange(
                    expected: currentBits,
                    desired: candidate.bitPattern,
                    ordering: .relaxed
                )
                if exchanged { break }
                currentBits = original
            }
        }
    }
}

private final class DeviceAggregate {
    let outputUID: String
    private(set) var specs: [TapSpec]
    private let aggregateID: AudioObjectID
    private let ioProcID: AudioDeviceIOProcID
    private let taps: [AudioObjectID]
    private let tapDescriptions: [CATapDescription]
    private let keysToIndex: [String: Int]
    private let renderState: RenderState

    private init(
        outputUID: String,
        specs: [TapSpec],
        aggregateID: AudioObjectID,
        ioProcID: AudioDeviceIOProcID,
        taps: [AudioObjectID],
        tapDescriptions: [CATapDescription],
        renderState: RenderState
    ) {
        self.outputUID = outputUID
        self.specs = specs
        self.aggregateID = aggregateID
        self.ioProcID = ioProcID
        self.taps = taps
        self.tapDescriptions = tapDescriptions
        var map: [String: Int] = [:]
        for (idx, spec) in specs.enumerated() {
            map[spec.key] = idx
        }
        self.keysToIndex = map
        self.renderState = renderState
    }

    static func build(
        outputUID: String,
        specs requested: [TapSpec],
        initialGains: [String: Float],
        rawSawAudio: UnsafeMutablePointer<Atomic<Bool>>,
        log: Logger
    ) -> DeviceAggregate? {
        var createdTaps: [AudioObjectID] = []
        var createdDescriptions: [CATapDescription] = []
        var createdSpecs: [TapSpec] = []
        var tapUUIDs: [UUID] = []
        var slices: [TapStreamSlice] = []
        var nextBufferIndex = 0

        for spec in requested {
            guard !spec.processObjects.isEmpty else { continue }
            let uuid = UUID()
            let desc = CATapDescription(stereoMixdownOfProcesses: spec.processObjects)
            desc.name = "MixBar: \(spec.key)"
            desc.uuid = uuid
            desc.isPrivate = true
            desc.muteBehavior = .mutedWhenTapped
            if #available(macOS 26.0, *) {
                desc.isProcessRestoreEnabled = true
            }

            var tapID: AudioObjectID = 0
            let status = AudioHardwareCreateProcessTap(desc, &tapID)
            guard status == noErr, tapID != 0 else {
                log.error("tap creation failed for \(spec.key, privacy: .public): \(status)")
                continue
            }

            let fmt = AudioObjectHelper.tapFormat(tapID)
            if let fmt {
                let isFloat32 = (fmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && fmt.mBitsPerChannel == 32
                if !isFloat32 {
                    log.error("unsupported non-Float32 tap format for \(spec.key, privacy: .public): flags=\(fmt.mFormatFlags) bits=\(fmt.mBitsPerChannel)")
                    AudioHardwareDestroyProcessTap(tapID)
                    continue
                }
            }
            let channels = max(1, Int(fmt?.mChannelsPerFrame ?? 2))
            let isNonInterleaved = ((fmt?.mFormatFlags ?? 0) & kAudioFormatFlagIsNonInterleaved) != 0
            let bufCount = isNonInterleaved ? channels : 1

            slices.append(
                TapStreamSlice(
                    tapIndex: createdSpecs.count,
                    bufferStart: nextBufferIndex,
                    bufferCount: bufCount,
                    isNonInterleaved: isNonInterleaved,
                    channels: channels
                )
            )
            nextBufferIndex += bufCount
            createdTaps.append(tapID)
            createdDescriptions.append(desc)
            createdSpecs.append(spec)
            tapUUIDs.append(uuid)
        }

        guard !createdTaps.isEmpty else { return nil }

        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MixBar Mixer",
            kAudioAggregateDeviceUIDKey: "\(TapEngine.aggregateUIDPrefix)\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: tapUUIDs.map {
                [kAudioSubTapUIDKey: $0.uuidString, kAudioSubTapDriftCompensationKey: true]
            }
        ]

        var deviceID: AudioObjectID = 0
        let aggStatus = AudioHardwareCreateAggregateDevice(composition as CFDictionary, &deviceID)
        guard aggStatus == noErr, deviceID != 0 else {
            log.error("aggregate creation failed for \(outputUID, privacy: .public): \(aggStatus)")
            createdTaps.forEach { AudioHardwareDestroyProcessTap($0) }
            return nil
        }

        // Cross-check aggregate input buffer layout and guard against unexpected duplex input buffers.
        let actualInputChannels = AudioObjectHelper.bufferChannelCounts(deviceID, scope: kAudioObjectPropertyScopeInput)
        if !actualInputChannels.isEmpty && actualInputChannels.count != nextBufferIndex {
            if actualInputChannels.count == createdTaps.count {
                slices = actualInputChannels.enumerated().map { idx, ch in
                    TapStreamSlice(tapIndex: idx, bufferStart: idx, bufferCount: 1, isNonInterleaved: false, channels: max(1, ch))
                }
            } else if actualInputChannels.count > nextBufferIndex {
                // On duplex sub-devices, hardware input buffers may precede or trail tap buffers.
                // Check output stream format count log for diagnosis and bind tail buffers conservatively.
                let offset = actualInputChannels.count - nextBufferIndex
                log.warning("aggregate input buffer count \(actualInputChannels.count) != expected \(nextBufferIndex) on \(outputUID, privacy: .public); shifting slices by \(offset)")
                slices = slices.map { s in
                    TapStreamSlice(
                        tapIndex: s.tapIndex,
                        bufferStart: s.bufferStart + offset,
                        bufferCount: s.bufferCount,
                        isNonInterleaved: s.isNonInterleaved,
                        channels: s.channels
                    )
                }
            } else {
                log.error("aggregate input buffer count \(actualInputChannels.count) < expected \(nextBufferIndex) on \(outputUID, privacy: .public)")
                AudioHardwareDestroyAggregateDevice(deviceID)
                createdTaps.forEach { AudioHardwareDestroyProcessTap($0) }
                return nil
            }
        }

        let sampleRate = AudioObjectHelper.value(deviceID, kAudioDevicePropertyNominalSampleRate, default: Float64(48000)) ?? 48000
        let targets = createdSpecs.map { $0.linearGain }
        let starts = createdSpecs.map { initialGains[$0.key] ?? $0.linearGain }
        let state = RenderState(
            slicesArray: slices,
            actualInputBufferCount: actualInputChannels.count,
            initialTargetGains: targets,
            initialCurrentGains: starts,
            sampleRate: sampleRate,
            rawSawAudio: rawSawAudio
        )

        var procID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, nil) { _, input, _, output, _ in
            state.render(input: input, output: output)
        }
        guard ioStatus == noErr, let procID else {
            log.error("IOProc creation failed: \(ioStatus)")
            AudioHardwareDestroyAggregateDevice(deviceID)
            createdTaps.forEach { AudioHardwareDestroyProcessTap($0) }
            return nil
        }

        let startStatus = AudioDeviceStart(deviceID, procID)
        guard startStatus == noErr else {
            log.error("AudioDeviceStart failed: \(startStatus)")
            AudioDeviceDestroyIOProcID(deviceID, procID)
            AudioHardwareDestroyAggregateDevice(deviceID)
            createdTaps.forEach { AudioHardwareDestroyProcessTap($0) }
            return nil
        }

        log.info("mixing \(createdSpecs.count, privacy: .public) app(s) on \(outputUID, privacy: .public) at \(sampleRate, privacy: .public) Hz")
        return DeviceAggregate(
            outputUID: outputUID,
            specs: createdSpecs,
            aggregateID: deviceID,
            ioProcID: procID,
            taps: createdTaps,
            tapDescriptions: createdDescriptions,
            renderState: state
        )
    }

    func setGain(_ linearGain: Float, for key: String) -> Bool {
        guard let idx = keysToIndex[key] else { return false }
        renderState.targetGains[idx].store(linearGain.bitPattern, ordering: .relaxed)
        specs[idx] = TapSpec(
            key: specs[idx].key,
            processObjects: specs[idx].processObjects,
            targetOutputUID: specs[idx].targetOutputUID,
            linearGain: linearGain
        )
        return true
    }

    func updateProcesses(for key: String, processObjects: [UInt32]) -> Bool {
        guard let idx = keysToIndex[key] else { return false }
        let desc = tapDescriptions[idx]
        desc.processes = processObjects
        guard AudioObjectHelper.setTapDescription(taps[idx], description: desc) else {
            return false
        }
        specs[idx] = TapSpec(
            key: specs[idx].key,
            processObjects: processObjects,
            targetOutputUID: specs[idx].targetOutputUID,
            linearGain: specs[idx].linearGain
        )
        return true
    }

    func readAndResetPeaks() -> [String: Float] {
        var out: [String: Float] = [:]
        for (key, idx) in keysToIndex {
            let bits = renderState.peaks[idx].exchange(Float(0).bitPattern, ordering: .relaxed)
            out[key] = Float(bitPattern: bits)
        }
        return out
    }

    func teardown() {
        AudioDeviceStop(aggregateID, ioProcID)
        AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        AudioHardwareDestroyAggregateDevice(aggregateID)
        taps.forEach { AudioHardwareDestroyProcessTap($0) }
    }
}
