import Foundation

/// Describes how one CoreAudio process tap maps to contiguous buffers in an aggregate IOProc input list.
public struct TapStreamSlice: Sendable, Equatable {
    public let tapIndex: Int
    public let bufferStart: Int
    public let bufferCount: Int
    public let isNonInterleaved: Bool
    public let channels: Int

    public init(
        tapIndex: Int,
        bufferStart: Int,
        bufferCount: Int,
        isNonInterleaved: Bool,
        channels: Int
    ) {
        self.tapIndex = tapIndex
        self.bufferStart = bufferStart
        self.bufferCount = bufferCount
        self.isNonInterleaved = isNonInterleaved
        self.channels = channels
    }
}

/// Lightweight mutable Float32 PCM buffer view shared between CoreAudio IOProc and unit tests.
public struct AudioBufferView {
    public let data: UnsafeMutablePointer<Float>
    public let channelCount: Int
    public let frameCount: Int

    public init(data: UnsafeMutablePointer<Float>, channelCount: Int, frameCount: Int) {
        self.data = data
        self.channelCount = channelCount
        self.frameCount = frameCount
    }
}

public enum DSPMixer {
    /// Zero-allocation real-time mixing routine.
    ///
    /// When `lastTargetGains` and `rampRemaining` are provided, ramping spans the full `rampFrames`
    /// duration across multiple small IO callbacks (e.g. 64- or 128-frame buffers) without clicks.
    ///
    /// - Returns: `true` if any raw input sample across any tap exceeded `1e-6` BEFORE gain scaling.
    @discardableResult
    public static func mixRaw(
        inputs: UnsafeBufferPointer<AudioBufferView>,
        outputs: UnsafeBufferPointer<AudioBufferView>,
        slices: UnsafeBufferPointer<TapStreamSlice>,
        currentGains: UnsafeMutablePointer<Float>,
        targetGains: UnsafeBufferPointer<Float>,
        peaks: UnsafeMutablePointer<Float>,
        rampFrames: Int,
        lastTargetGains: UnsafeMutablePointer<Float>? = nil,
        rampRemaining: UnsafeMutablePointer<Int>? = nil,
        bassConfig: BassFilterConfig? = nil,
        targetBassAmount: Float = 0,
        currentBassAmount: UnsafeMutablePointer<Float>? = nil,
        cachedBassAmount: UnsafeMutablePointer<Float>? = nil,
        cachedBassCoeffs: UnsafeMutablePointer<BiquadCoefficients>? = nil,
        bassChannelStates: UnsafeMutablePointer<BiquadChannelState>? = nil,
        bassChannelCount: Int = 0,
        limiterConfig: OutputLimiterConfig? = nil,
        limiterState: UnsafeMutablePointer<OutputLimiterState>? = nil
    ) -> Bool {
        // 1. Clear every output buffer completely.
        var maxOutputFrames = 0
        for outIdx in 0..<outputs.count {
            let outBuf = outputs[outIdx]
            let sampleCount = outBuf.frameCount * outBuf.channelCount
            if sampleCount > 0 {
                outBuf.data.initialize(repeating: 0, count: sampleCount)
                if outBuf.frameCount > maxOutputFrames {
                    maxOutputFrames = outBuf.frameCount
                }
            }
        }

        let effectiveRamp = max(1, rampFrames)
        var sawAnyNonZeroInput = false

        // 2. Sum each tap slice into the output buffers with linear per-sample gain ramping.
        for sliceIdx in 0..<slices.count {
            let slice = slices[sliceIdx]
            let tapIdx = slice.tapIndex
            guard tapIdx >= 0, tapIdx < targetGains.count else { continue }
            guard slice.bufferStart >= 0,
                  slice.bufferCount > 0,
                  slice.bufferStart + slice.bufferCount <= inputs.count,
                  slice.channels > 0 else { continue }

            let targetGain = targetGains[tapIdx]
            let startGain = currentGains[tapIdx]

            let firstInput = inputs[slice.bufferStart]
            let sourceFrames = firstInput.frameCount
            if sourceFrames <= 0 { continue }

            // Compute remaining ramp frames across callbacks when state buffers are supplied.
            let remainingSpan: Int
            if let lastTargets = lastTargetGains, let remaining = rampRemaining {
                if abs(lastTargets[tapIdx] - targetGain) > 1e-6 {
                    lastTargets[tapIdx] = targetGain
                    remaining[tapIdx] = abs(startGain - targetGain) > 1e-6 ? effectiveRamp : 0
                }
                remainingSpan = remaining[tapIdx]
            } else {
                remainingSpan = abs(startGain - targetGain) > 1e-6 ? effectiveRamp : 0
            }

            let step: Float = remainingSpan > 0 ? (targetGain - startGain) / Float(remainingSpan) : 0
            var tapPeak: Float = 0

            // Fast raw-signal probe even when fully muted so TCC detection still works.
            if startGain <= 0 && targetGain <= 0 {
                if hasNonZeroRawSignal(inputs: inputs, slice: slice, frames: sourceFrames) {
                    sawAnyNonZeroInput = true
                }
                peaks[tapIdx] = 0
                currentGains[tapIdx] = 0
                if let remaining = rampRemaining { remaining[tapIdx] = 0 }
                continue
            }

            let monoToMulti = (slice.channels == 1)
            var outChannelOffset = 0
            var tapFramesRendered = 0

            for outIdx in 0..<outputs.count {
                let outBuf = outputs[outIdx]
                guard outBuf.channelCount > 0, outBuf.frameCount > 0 else { continue }
                let frames = min(sourceFrames, outBuf.frameCount)
                if frames > tapFramesRendered { tapFramesRendered = frames }
                let outChannels = outBuf.channelCount
                let outPtr = outBuf.data

                for outCh in 0..<outChannels {
                    let logicalCh = outChannelOffset + outCh
                    let srcCh: Int
                    if monoToMulti {
                        guard logicalCh < 2 else { continue }
                        srcCh = 0
                    } else {
                        guard logicalCh < slice.channels else { continue }
                        srcCh = logicalCh
                    }

                    let srcBuf: AudioBufferView
                    let srcStride: Int
                    let srcBaseOffset: Int
                    if slice.isNonInterleaved {
                        guard srcCh < slice.bufferCount else { continue }
                        srcBuf = inputs[slice.bufferStart + srcCh]
                        guard srcBuf.channelCount > 0, srcBuf.frameCount >= frames else { continue }
                        srcStride = srcBuf.channelCount
                        srcBaseOffset = 0
                    } else {
                        srcBuf = inputs[slice.bufferStart]
                        guard srcCh < srcBuf.channelCount, srcBuf.frameCount >= frames else { continue }
                        srcStride = srcBuf.channelCount
                        srcBaseOffset = srcCh
                    }

                    let srcPtr = srcBuf.data
                    var frame = 0
                    while frame < frames {
                        let rawSample = srcPtr[frame * srcStride + srcBaseOffset]
                        if abs(rawSample) > 1e-6 {
                            sawAnyNonZeroInput = true
                        }
                        let gain: Float
                        if remainingSpan > 0 && frame < remainingSpan {
                            gain = startGain + step * Float(frame + 1)
                        } else {
                            gain = targetGain
                        }
                        let scaled = VolumeCurve.flushDenormal(rawSample * gain)
                        let absScaled = abs(scaled)
                        if absScaled > tapPeak {
                            tapPeak = absScaled
                        }
                        outPtr[frame * outChannels + outCh] += scaled
                        frame += 1
                    }
                }
                outChannelOffset += outChannels
            }

            let advanced = tapFramesRendered > 0 ? tapFramesRendered : min(sourceFrames, maxOutputFrames)
            if remainingSpan <= 0 || advanced >= remainingSpan {
                currentGains[tapIdx] = targetGain
                if let remaining = rampRemaining { remaining[tapIdx] = 0 }
            } else {
                currentGains[tapIdx] = startGain + step * Float(advanced)
                if let remaining = rampRemaining { remaining[tapIdx] = remainingSpan - advanced }
            }
            peaks[tapIdx] = min(tapPeak, 2.0)
        }

        // 3. Apply optional low-shelf bass boost before final soft limiting.
        if let bassConfig,
           let curBass = currentBassAmount,
           let cacheBass = cachedBassAmount,
           let cacheCoeffs = cachedBassCoeffs,
           let states = bassChannelStates,
           bassChannelCount > 0 {
            BassFilter.processOutputs(
                outputs: outputs,
                config: bassConfig,
                targetAmount: targetBassAmount,
                currentAmount: &curBass.pointee,
                cachedAmount: &cacheBass.pointee,
                cachedCoefficients: &cacheCoeffs.pointee,
                channelStates: states,
                maxChannelStates: bassChannelCount
            )
        }

        // 4. Optional stereo-linked feedforward peak limiter to prevent bass-boost distortion.
        if let limiterConfig, let limiterState {
            OutputLimiter.processOutputs(
                outputs: outputs,
                config: limiterConfig,
                state: &limiterState.pointee
            )
        }

        // 5. Safety soft-limit ceiling for sub-millisecond attack transients and non-finite guards.
        for outIdx in 0..<outputs.count {
            let outBuf = outputs[outIdx]
            let sampleCount = outBuf.frameCount * outBuf.channelCount
            let ptr = outBuf.data
            var i = 0
            while i < sampleCount {
                ptr[i] = VolumeCurve.softLimit(VolumeCurve.flushDenormal(ptr[i]))
                i += 1
            }
        }

        return sawAnyNonZeroInput
    }

    @discardableResult
    public static func mix(
        inputs: [AudioBufferView],
        outputs: [AudioBufferView],
        slices: [TapStreamSlice],
        currentGains: UnsafeMutablePointer<Float>,
        targetGains: [Float],
        peaks: UnsafeMutablePointer<Float>,
        rampFrames: Int,
        lastTargetGains: UnsafeMutablePointer<Float>? = nil,
        rampRemaining: UnsafeMutablePointer<Int>? = nil,
        bassConfig: BassFilterConfig? = nil,
        targetBassAmount: Float = 0,
        currentBassAmount: UnsafeMutablePointer<Float>? = nil,
        cachedBassAmount: UnsafeMutablePointer<Float>? = nil,
        cachedBassCoeffs: UnsafeMutablePointer<BiquadCoefficients>? = nil,
        bassChannelStates: UnsafeMutablePointer<BiquadChannelState>? = nil,
        bassChannelCount: Int = 0,
        limiterConfig: OutputLimiterConfig? = nil,
        limiterState: UnsafeMutablePointer<OutputLimiterState>? = nil
    ) -> Bool {
        inputs.withUnsafeBufferPointer { inPtr in
            outputs.withUnsafeBufferPointer { outPtr in
                slices.withUnsafeBufferPointer { slicePtr in
                    targetGains.withUnsafeBufferPointer { gainPtr in
                        mixRaw(
                            inputs: inPtr,
                            outputs: outPtr,
                            slices: slicePtr,
                            currentGains: currentGains,
                            targetGains: gainPtr,
                            peaks: peaks,
                            rampFrames: rampFrames,
                            lastTargetGains: lastTargetGains,
                            rampRemaining: rampRemaining,
                            bassConfig: bassConfig,
                            targetBassAmount: targetBassAmount,
                            currentBassAmount: currentBassAmount,
                            cachedBassAmount: cachedBassAmount,
                            cachedBassCoeffs: cachedBassCoeffs,
                            bassChannelStates: bassChannelStates,
                            bassChannelCount: bassChannelCount,
                            limiterConfig: limiterConfig,
                            limiterState: limiterState
                        )
                    }
                }
            }
        }
    }

    @inline(__always)
    private static func hasNonZeroRawSignal(
        inputs: UnsafeBufferPointer<AudioBufferView>,
        slice: TapStreamSlice,
        frames: Int
    ) -> Bool {
        for offset in 0..<slice.bufferCount {
            let buf = inputs[slice.bufferStart + offset]
            let count = min(frames, buf.frameCount) * buf.channelCount
            if count <= 0 { continue }
            let ptr = buf.data
            var i = 0
            while i < count {
                if abs(ptr[i]) > 1e-6 {
                    return true
                }
                i += 1
            }
        }
        return false
    }
}
