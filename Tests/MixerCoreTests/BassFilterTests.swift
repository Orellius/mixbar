import Foundation
import Testing
@testable import MixerCore

@Suite("BassFilter")
struct BassFilterTests {
    private static let sampleRate = 48_000.0

    private static func makeSine(freq: Double, frames: Int, amplitude: Float = 0.25) -> [Float] {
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

    @Test("100% Bass Boost boosts 50 Hz by >= 7.5 dB while leaving 4 kHz near -2 dB pre-trim")
    func frequencyResponse() {
        let frames = 16_384
        let config = BassFilterConfig(sampleRate: Self.sampleRate, cutoffHz: 95.0, slope: 0.75, maxBoostDB: 12.0, maxPreTrimDB: 2.0)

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

        let low = process(freq: 50.0)
        let lowGainDB = 20.0 * log10(low.outRMS / low.inRMS)
        #expect(lowGainDB >= 7.5 && lowGainDB <= 10.5)

        let high = process(freq: 4000.0)
        let highGainDB = 20.0 * log10(high.outRMS / high.inRMS)
        #expect(abs(highGainDB - (-2.0)) <= 0.5)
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
            // Right channel must stay strictly silent.
            for f in 0..<frames {
                #expect(data[f * 2 + 1] == 0)
            }
        }
    }

    @Test("Full-scale 50 Hz sine through DSPMixer with 100% Bass Boost stays soft-limited in [-1, 1]")
    func fullScaleSoftLimited() {
        let frames = 2048
        var inData = Self.makeSine(freq: 50.0, frames: frames, amplitude: 1.0)
        var outData = [Float](repeating: 0, count: frames * 2)
        var currentGains: [Float] = [1.0]
        var peaks: [Float] = [0.0]
        let slice = TapStreamSlice(tapIndex: 0, bufferStart: 0, bufferCount: 1, isNonInterleaved: false, channels: 2)
        let config = BassFilterConfig(sampleRate: Self.sampleRate)
        var curBass: Float = 1.0
        var cacheBass: Float = 1.0
        var cacheCoeffs = config.coefficients(forAmount: 1.0)
        var states = [BiquadChannelState(), BiquadChannelState()]

        inData.withUnsafeMutableBufferPointer { inPtr in
            outData.withUnsafeMutableBufferPointer { outPtr in
                currentGains.withUnsafeMutableBufferPointer { gPtr in
                    peaks.withUnsafeMutableBufferPointer { pPtr in
                        states.withUnsafeMutableBufferPointer { sPtr in
                            _ = DSPMixer.mix(
                                inputs: [AudioBufferView(data: inPtr.baseAddress!, channelCount: 2, frameCount: frames)],
                                outputs: [AudioBufferView(data: outPtr.baseAddress!, channelCount: 2, frameCount: frames)],
                                slices: [slice],
                                currentGains: gPtr.baseAddress!,
                                targetGains: [1.0],
                                peaks: pPtr.baseAddress!,
                                rampFrames: 1,
                                bassConfig: config,
                                targetBassAmount: 1.0,
                                currentBassAmount: &curBass,
                                cachedBassAmount: &cacheBass,
                                cachedBassCoeffs: &cacheCoeffs,
                                bassChannelStates: sPtr.baseAddress!,
                                bassChannelCount: 2
                            )
                        }
                    }
                }
            }
        }
        #expect(outData.allSatisfy { $0.isFinite && $0 >= -1.0 && $0 <= 1.0 })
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
