import Foundation
import Testing
@testable import MixerCore

@Suite("BassFilter")
struct BassFilterTests {
    private static let sampleRate = 48_000.0

    private static func makeSine(freq: Double, frames: Int, amplitude: Float = 0.25, sampleRate: Double = sampleRate) -> [Float] {
        var data = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let v = amplitude * Float(sin(2.0 * Double.pi * freq * Double(i) / sampleRate))
            data[i * 2] = v
            data[i * 2 + 1] = v
        }
        return data
    }

    private static func rms(_ data: [Float], startFrame: Int, channel: Int = 0) -> Double {
        let totalFrames = data.count / 2
        var sumSq = 0.0
        var count = 0
        for i in startFrame..<totalFrames {
            let s = Double(data[i * 2 + channel])
            sumSq += s * s
            count += 1
        }
        return count > 0 ? sqrt(sumSq / Double(count)) : 0
    }

    private static func measureTHDPercent(interleaved: [Float], startFrame: Int, frameCount: Int, cycles: Int, channel: Int = 0) -> Double {
        var harmonics: [Double] = []
        let nDouble = Double(frameCount)
        for k in 1...14 {
            let bin = Double(k * cycles)
            var re = 0.0
            var im = 0.0
            for n in 0..<frameCount {
                let sample = Double(interleaved[(startFrame + n) * 2 + channel])
                let angle = 2.0 * Double.pi * bin * Double(n) / nDouble
                re += sample * cos(angle)
                im -= sample * sin(angle)
            }
            harmonics.append(hypot(re, im) * 2.0 / nDouble)
        }
        let fundamental = harmonics[0]
        guard fundamental > 1e-12 else { return 0 }
        let sumSq = harmonics.dropFirst().reduce(0.0) { $0 + $1 * $1 }
        return 100.0 * sqrt(sumSq) / fundamental
    }

    @Test("Amount 0% produces bit-exact bypass")
    func bypassExact() {
        let config = BassFilterConfig(sampleRate: Self.sampleRate)
        let original = Self.makeSine(freq: 60, frames: 512)
        var buffer = original
        var cur: Float = 0
        var cached: Float = 0
        var coeffs = BiquadCoefficients.identity
        var states = [BiquadChannelState(), BiquadChannelState()]

        buffer.withUnsafeMutableBufferPointer { bufPtr in
            states.withUnsafeMutableBufferPointer { statePtr in
                let views = [AudioBufferView(data: bufPtr.baseAddress!, channelCount: 2, frameCount: 512)]
                views.withUnsafeBufferPointer { outPtr in
                    BassFilter.processOutputs(
                        outputs: outPtr,
                        config: config,
                        targetAmount: 0,
                        currentAmount: &cur,
                        cachedAmount: &cached,
                        cachedCoefficients: &coeffs,
                        channelStates: statePtr.baseAddress!,
                        maxChannelStates: 2
                    )
                }
            }
        }
        #expect(buffer == original)
    }

    @Test("100% Bass Boost with S=1.0 and 0 dB pre-trim shapes 50/95/190/4000 Hz cleanly")
    func frequencyResponse() {
        let frames = 16_384
        let config = BassFilterConfig(sampleRate: Self.sampleRate)

        func process(freq: Double) -> (inRMS: Double, outRMS: Double) {
            let input = Self.makeSine(freq: freq, frames: frames, amplitude: 0.2)
            var output = input
            var cur: Float = 1.0
            var cached: Float = 1.0
            var coeffs = config.coefficients(forAmount: 1.0)
            var states = [BiquadChannelState(), BiquadChannelState()]

            output.withUnsafeMutableBufferPointer { bufPtr in
                states.withUnsafeMutableBufferPointer { statePtr in
                    let views = [AudioBufferView(data: bufPtr.baseAddress!, channelCount: 2, frameCount: frames)]
                    views.withUnsafeBufferPointer { outPtr in
                        BassFilter.processOutputs(
                            outputs: outPtr,
                            config: config,
                            targetAmount: 1.0,
                            currentAmount: &cur,
                            cachedAmount: &cached,
                            cachedCoefficients: &coeffs,
                            channelStates: statePtr.baseAddress!,
                            maxChannelStates: 2
                        )
                    }
                }
            }
            return (Self.rms(input, startFrame: frames / 2), Self.rms(output, startFrame: frames / 2))
        }

        let gain50 = 20.0 * log10(process(freq: 50.0).outRMS / process(freq: 50.0).inRMS)
        #expect(gain50 >= 10.2 && gain50 <= 11.6)

        let gain95 = 20.0 * log10(process(freq: 95.0).outRMS / process(freq: 95.0).inRMS)
        #expect(gain95 >= 5.6 && gain95 <= 6.4)

        let gain190 = 20.0 * log10(process(freq: 190.0).outRMS / process(freq: 190.0).inRMS)
        #expect(gain190 >= 0.4 && gain190 <= 1.3)

        let gain4k = 20.0 * log10(process(freq: 4000.0).outRMS / process(freq: 4000.0).inRMS)
        #expect(abs(gain4k) <= 0.1)
    }

    @Test("Double precision keeps 192 kHz DC low-shelf error under 0.01 dB")
    func highSampleRatePrecision() {
        for rate in [48_000.0, 96_000.0, 192_000.0] {
            let config = BassFilterConfig(sampleRate: rate, cutoffHz: 95.0, slope: 1.0, maxBoostDB: 12.0, maxPreTrimDB: 0.0)
            let c = config.coefficients(forAmount: 1.0)
            let dcGain = (c.b0 + c.b1 + c.b2) / (1.0 + c.a1 + c.a2)
            let dcDB = 20.0 * log10(dcGain)
            #expect(abs(dcDB - 12.0) < 0.01)
        }
    }

    @Test("Rapid 0 -> 1 -> 0 sweeps stay finite and L/R states stay independent")
    func sweepStabilityAndChannelIndependence() {
        let config = BassFilterConfig(sampleRate: Self.sampleRate)
        let frames = 256
        var cur: Float = 0
        var cached: Float = 0
        var coeffs = BiquadCoefficients.identity
        var states = [BiquadChannelState(), BiquadChannelState()]

        let targets: [Float] = [1.0, 1.0, 0.0, 1.0, 0.5, 0.0, 0.0]
        for (idx, target) in targets.enumerated() {
            var data = [Float](repeating: 0, count: frames * 2)
            for f in 0..<frames {
                // Drive only left channel on even blocks, right strictly zero to verify independence.
                data[f * 2] = (idx % 2 == 0) ? 0.4 * Float(sin(Double(f) * 0.05)) : 0
                data[f * 2 + 1] = 0
            }
            data.withUnsafeMutableBufferPointer { bufPtr in
                states.withUnsafeMutableBufferPointer { statePtr in
                    let views = [AudioBufferView(data: bufPtr.baseAddress!, channelCount: 2, frameCount: frames)]
                    views.withUnsafeBufferPointer { outPtr in
                        BassFilter.processOutputs(
                            outputs: outPtr,
                            config: config,
                            targetAmount: target,
                            currentAmount: &cur,
                            cachedAmount: &cached,
                            cachedCoefficients: &coeffs,
                            channelStates: statePtr.baseAddress!,
                            maxChannelStates: 2
                        )
                    }
                }
            }
            #expect(data.allSatisfy { $0.isFinite })
            for f in 0..<frames {
                #expect(data[f * 2 + 1] == 0)
            }
        }
    }

    @Test("Per-sample coefficient interpolation prevents chunk-step discontinuities during fast 0->1 sweep")
    func smoothSweepNoZipperDiscontinuity() {
        let frames = 4096
        let config = BassFilterConfig(sampleRate: Self.sampleRate)
        var buffer = Self.makeSine(freq: 100.0, frames: frames, amplitude: 0.4)
        var cur: Float = 0.0
        var cached: Float = 0.0
        var coeffs = BiquadCoefficients.identity
        var states = [BiquadChannelState(), BiquadChannelState()]

        buffer.withUnsafeMutableBufferPointer { bufPtr in
            states.withUnsafeMutableBufferPointer { statePtr in
                let views = [AudioBufferView(data: bufPtr.baseAddress!, channelCount: 2, frameCount: frames)]
                views.withUnsafeBufferPointer { outPtr in
                    BassFilter.processOutputs(
                        outputs: outPtr,
                        config: config,
                        targetAmount: 1.0,
                        currentAmount: &cur,
                        cachedAmount: &cached,
                        cachedCoefficients: &coeffs,
                        channelStates: statePtr.baseAddress!,
                        maxChannelStates: 2
                    )
                }
            }
        }

        #expect(buffer.allSatisfy { $0.isFinite })
        let blockSize = 24 // 0.5 ms at 48 kHz
        var maxBoundary = 0.0
        var maxInterior = 0.0
        for n in 2..<frames {
            let y0 = Double(buffer[(n - 2) * 2])
            let y1 = Double(buffer[(n - 1) * 2])
            let y2 = Double(buffer[n * 2])
            let d2 = abs(y2 - 2.0 * y1 + y0)
            if n % blockSize == 0 {
                if d2 > maxBoundary { maxBoundary = d2 }
            } else {
                if d2 > maxInterior { maxInterior = d2 }
            }
        }
        #expect(maxInterior > 0)
        #expect(maxBoundary < maxInterior * 2.5)
    }

    @Test("Feedforward peak limiter holds +10 dB 50 Hz bass boost under 2% THD and within [-1, 1]")
    func fullScaleLimiterTHD() {
        let frames = 28_800 // 0.6s at 48 kHz
        var inData = Self.makeSine(freq: 50.0, frames: frames, amplitude: 1.0)
        var outData = [Float](repeating: 0, count: frames * 2)
        var currentGains: [Float] = [1.0]
        var peaks: [Float] = [0.0]
        let slice = TapStreamSlice(tapIndex: 0, bufferStart: 0, bufferCount: 1, isNonInterleaved: false, channels: 2)
        let bassConfig = BassFilterConfig(sampleRate: Self.sampleRate)
        var curBass: Float = 1.0
        var cacheBass: Float = 1.0
        var cacheCoeffs = bassConfig.coefficients(forAmount: 1.0)
        var states = [BiquadChannelState(), BiquadChannelState()]
        let limiterConfig = OutputLimiterConfig(sampleRate: Self.sampleRate)
        var limiterState = OutputLimiterState()

        inData.withUnsafeMutableBufferPointer { inPtr in
            outData.withUnsafeMutableBufferPointer { outPtr in
                currentGains.withUnsafeMutableBufferPointer { gPtr in
                    peaks.withUnsafeMutableBufferPointer { pPtr in
                        states.withUnsafeMutableBufferPointer { sPtr in
                            withUnsafeMutablePointer(to: &limiterState) { limPtr in
                                _ = DSPMixer.mix(
                                    inputs: [AudioBufferView(data: inPtr.baseAddress!, channelCount: 2, frameCount: frames)],
                                    outputs: [AudioBufferView(data: outPtr.baseAddress!, channelCount: 2, frameCount: frames)],
                                    slices: [slice],
                                    currentGains: gPtr.baseAddress!,
                                    targetGains: [1.0],
                                    peaks: pPtr.baseAddress!,
                                    rampFrames: 1,
                                    bassConfig: bassConfig,
                                    targetBassAmount: 1.0,
                                    currentBassAmount: &curBass,
                                    cachedBassAmount: &cacheBass,
                                    cachedBassCoeffs: &cacheCoeffs,
                                    bassChannelStates: sPtr.baseAddress!,
                                    bassChannelCount: 2,
                                    limiterConfig: limiterConfig,
                                    limiterState: limPtr
                                )
                            }
                        }
                    }
                }
            }
        }
        #expect(outData.allSatisfy { $0.isFinite && $0 >= -1.0 && $0 <= 1.0 })

        // Measure steady-state THD over the last 10 cycles of 50 Hz (9600 frames at 48 kHz).
        let cycles = 10
        let windowFrames = 960 * cycles
        let thd = Self.measureTHDPercent(
            interleaved: outData,
            startFrame: frames - windowFrames,
            frameCount: windowFrames,
            cycles: cycles
        )
        #expect(thd < 2.0)
    }

    @Test("Stereo-linked limiter preserves L/R balance on asymmetric peak")
    func stereoLinkedLimiterBalance() {
        let frames = 2048
        var buffer = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let s = Float(sin(2.0 * Double.pi * 100.0 * Double(i) / Self.sampleRate))
            buffer[i * 2] = 2.0 * s
            buffer[i * 2 + 1] = 0.5 * s
        }
        let config = OutputLimiterConfig(sampleRate: Self.sampleRate)
        var state = OutputLimiterState()

        buffer.withUnsafeMutableBufferPointer { bufPtr in
            let views = [AudioBufferView(data: bufPtr.baseAddress!, channelCount: 2, frameCount: frames)]
            views.withUnsafeBufferPointer { outPtr in
                OutputLimiter.processOutputs(outputs: outPtr, config: config, state: &state)
            }
        }

        let rmsL = Self.rms(buffer, startFrame: frames / 2, channel: 0)
        let rmsR = Self.rms(buffer, startFrame: frames / 2, channel: 1)
        #expect(rmsR > 0)
        #expect(abs((rmsL / rmsR) - 4.0) < 0.04)
        // Steady-state samples after the 0.3-0.4 ms attack window stay strictly within [-1, 1];
        // DSPMixer applies VolumeCurve.softLimit right after OutputLimiter for initial attack transients.
        let steadyStart = (frames / 2) * 2
        #expect(buffer.allSatisfy { $0.isFinite })
        #expect(buffer[steadyStart...].allSatisfy { abs($0) <= 1.0 })
    }

    @Test("Limiter leaves audio below threshold bit-exact")
    func limiterTransparentBelowThreshold() {
        let original = Self.makeSine(freq: 100.0, frames: 1024, amplitude: 0.5)
        var buffer = original
        let config = OutputLimiterConfig(sampleRate: Self.sampleRate)
        var state = OutputLimiterState()

        buffer.withUnsafeMutableBufferPointer { bufPtr in
            let views = [AudioBufferView(data: bufPtr.baseAddress!, channelCount: 2, frameCount: 1024)]
            views.withUnsafeBufferPointer { outPtr in
                OutputLimiter.processOutputs(outputs: outPtr, config: config, state: &state)
            }
        }
        #expect(buffer == original)
    }

    @Test("Mismatched output buffer frame counts preserve channel state indices")
    func mismatchedBufferFrameCountsKeepStateIndices() {
        let config = BassFilterConfig(sampleRate: Self.sampleRate)
        var buf0 = [Float](repeating: 0.25, count: 24)
        var buf1 = [Float](repeating: 0.5, count: 64)
        var cur: Float = 1.0
        var cached: Float = 1.0
        var coeffs = config.coefficients(forAmount: 1.0)
        var states = [BiquadChannelState(), BiquadChannelState()]

        // Reference run for buf1 alone in slot 0 to capture expected final state.
        var refBuf = [Float](repeating: 0.5, count: 64)
        var refCur: Float = 1.0
        var refCached: Float = 1.0
        var refCoeffs = coeffs
        var refStates = [BiquadChannelState()]
        refBuf.withUnsafeMutableBufferPointer { refPtr in
            refStates.withUnsafeMutableBufferPointer { rsPtr in
                let views = [AudioBufferView(data: refPtr.baseAddress!, channelCount: 1, frameCount: 64)]
                views.withUnsafeBufferPointer { outPtr in
                    BassFilter.processOutputs(
                        outputs: outPtr,
                        config: config,
                        targetAmount: 1.0,
                        currentAmount: &refCur,
                        cachedAmount: &refCached,
                        cachedCoefficients: &refCoeffs,
                        channelStates: rsPtr.baseAddress!,
                        maxChannelStates: 1
                    )
                }
            }
        }

        buf0.withUnsafeMutableBufferPointer { p0 in
            buf1.withUnsafeMutableBufferPointer { p1 in
                states.withUnsafeMutableBufferPointer { sPtr in
                    let views = [
                        AudioBufferView(data: p0.baseAddress!, channelCount: 1, frameCount: 24),
                        AudioBufferView(data: p1.baseAddress!, channelCount: 1, frameCount: 64)
                    ]
                    views.withUnsafeBufferPointer { outPtr in
                        BassFilter.processOutputs(
                            outputs: outPtr,
                            config: config,
                            targetAmount: 1.0,
                            currentAmount: &cur,
                            cachedAmount: &cached,
                            cachedCoefficients: &coeffs,
                            channelStates: sPtr.baseAddress!,
                            maxChannelStates: 2
                        )
                    }
                }
            }
        }

        // buf0 only spans the first 24-frame chunk; buf1 must keep writing exclusively to states[1].
        #expect(states[1].z1 == refStates[0].z1)
        #expect(states[1].z2 == refStates[0].z2)
        #expect(states[0].z1 != states[1].z1)
        #expect(buf1 == refBuf)
    }

    @Test("LevelStore persists bass boost per device and evicts zero values")
    func storePersistenceAndEviction() {
        let store = LevelStore(backing: InMemoryBackingStore())
        #expect(store.bassBoost(for: "speakers") == 0)
        store.setBassBoost(0.65, for: "speakers")
        store.setBassBoost(0.25, for: "headphones")
        #expect(abs(store.bassBoost(for: "speakers") - 0.65) < 1e-5)
        #expect(abs(store.bassBoost(for: "headphones") - 0.25) < 1e-5)

        store.setBassBoost(0.0, for: "speakers")
        #expect(store.storedBass["speakers"] == nil)
        #expect(store.bassBoost(for: "headphones") > 0.2)

        store.forgetAllBass()
        #expect(store.storedBass.isEmpty)
    }
}
