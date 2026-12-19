import Testing
@testable import MixerCore

@Suite("DSPMixer")
struct DSPMixerTests {
    @Test("Interleaved stereo to interleaved stereo ramps smoothly without jumps")
    func interleavedRampAndPeak() {
        let frames = 4
        var inData: [Float] = [1, 1, 1, 1, 1, 1, 1, 1]
        var outData = [Float](repeating: 0, count: frames * 2)
        var currentGains: [Float] = [0.0]
        var peaks: [Float] = [0.0]
        let slice = TapStreamSlice(tapIndex: 0, bufferStart: 0, bufferCount: 1, isNonInterleaved: false, channels: 2)

        let sawAudio = inData.withUnsafeMutableBufferPointer { inPtr in
            outData.withUnsafeMutableBufferPointer { outPtr in
                currentGains.withUnsafeMutableBufferPointer { curPtr in
                    peaks.withUnsafeMutableBufferPointer { peakPtr in
                        DSPMixer.mix(
                            inputs: [AudioBufferView(data: inPtr.baseAddress!, channelCount: 2, frameCount: frames)],
                            outputs: [AudioBufferView(data: outPtr.baseAddress!, channelCount: 2, frameCount: frames)],
                            slices: [slice],
                            currentGains: curPtr.baseAddress!,
                            targetGains: [0.8],
                            peaks: peakPtr.baseAddress!,
                            rampFrames: 4
                        )
                    }
                }
            }
        }

        #expect(sawAudio == true)
        #expect(abs(outData[0] - 0.2) < 1e-5)
        #expect(abs(outData[2] - 0.4) < 1e-5)
        #expect(abs(outData[4] - 0.6) < 1e-5)
        #expect(abs(outData[6] - 0.8) < 1e-5)
        #expect(abs(currentGains[0] - 0.8) < 1e-5)
        #expect(abs(peaks[0] - 0.8) < 1e-5)
    }

    @Test("Planar stereo tap mixes cleanly into interleaved stereo output")
    func planarToInterleaved() {
        let frames = 2
        var left: [Float] = [0.4, 0.8]
        var right: [Float] = [-0.2, -0.6]
        var outData = [Float](repeating: 0, count: frames * 2)
        var currentGains: [Float] = [0.5]
        var peaks: [Float] = [0.0]
        let slice = TapStreamSlice(tapIndex: 0, bufferStart: 0, bufferCount: 2, isNonInterleaved: true, channels: 2)

        left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                outData.withUnsafeMutableBufferPointer { outPtr in
                    currentGains.withUnsafeMutableBufferPointer { curPtr in
                        peaks.withUnsafeMutableBufferPointer { peakPtr in
                            _ = DSPMixer.mix(
                                inputs: [
                                    AudioBufferView(data: lPtr.baseAddress!, channelCount: 1, frameCount: frames),
                                    AudioBufferView(data: rPtr.baseAddress!, channelCount: 1, frameCount: frames)
                                ],
                                outputs: [AudioBufferView(data: outPtr.baseAddress!, channelCount: 2, frameCount: frames)],
                                slices: [slice],
                                currentGains: curPtr.baseAddress!,
                                targetGains: [0.5],
                                peaks: peakPtr.baseAddress!,
                                rampFrames: 1
                            )
                        }
                    }
                }
            }
        }

        #expect(abs(outData[0] - 0.2) < 1e-5)
        #expect(abs(outData[1] - (-0.1)) < 1e-5)
        #expect(abs(outData[2] - 0.4) < 1e-5)
        #expect(abs(outData[3] - (-0.3)) < 1e-5)
    }

    @Test("Interleaved stereo tap mixes cleanly into planar stereo output")
    func interleavedToPlanar() {
        let frames = 2
        var inData: [Float] = [0.5, -0.5, 1.0, -1.0]
        var outL = [Float](repeating: 0, count: frames)
        var outR = [Float](repeating: 0, count: frames)
        var currentGains: [Float] = [1.0]
        var peaks: [Float] = [0.0]
        let slice = TapStreamSlice(tapIndex: 0, bufferStart: 0, bufferCount: 1, isNonInterleaved: false, channels: 2)

        inData.withUnsafeMutableBufferPointer { inPtr in
            outL.withUnsafeMutableBufferPointer { lPtr in
                outR.withUnsafeMutableBufferPointer { rPtr in
                    currentGains.withUnsafeMutableBufferPointer { curPtr in
                        peaks.withUnsafeMutableBufferPointer { peakPtr in
                            _ = DSPMixer.mix(
                                inputs: [AudioBufferView(data: inPtr.baseAddress!, channelCount: 2, frameCount: frames)],
                                outputs: [
                                    AudioBufferView(data: lPtr.baseAddress!, channelCount: 1, frameCount: frames),
                                    AudioBufferView(data: rPtr.baseAddress!, channelCount: 1, frameCount: frames)
                                ],
                                slices: [slice],
                                currentGains: curPtr.baseAddress!,
                                targetGains: [0.5],
                                peaks: peakPtr.baseAddress!,
                                rampFrames: 1
                            )
                        }
                    }
                }
            }
        }

        #expect(abs(outL[0] - 0.25) < 1e-5)
        #expect(abs(outR[0] - (-0.25)) < 1e-5)
        #expect(abs(outL[1] - 0.5) < 1e-5)
        #expect(abs(outR[1] - (-0.5)) < 1e-5)
    }

    @Test("Mono tap duplicates into L/R and ignores surround channels on 6ch output")
    func monoToSixChannel() {
        let frames = 2
        var mono: [Float] = [0.6, 0.4]
        var outData = [Float](repeating: 99, count: frames * 6)
        var currentGains: [Float] = [1.0]
        var peaks: [Float] = [0.0]
        let slice = TapStreamSlice(tapIndex: 0, bufferStart: 0, bufferCount: 1, isNonInterleaved: false, channels: 1)

        mono.withUnsafeMutableBufferPointer { inPtr in
            outData.withUnsafeMutableBufferPointer { outPtr in
                currentGains.withUnsafeMutableBufferPointer { curPtr in
                    peaks.withUnsafeMutableBufferPointer { peakPtr in
                        _ = DSPMixer.mix(
                            inputs: [AudioBufferView(data: inPtr.baseAddress!, channelCount: 1, frameCount: frames)],
                            outputs: [AudioBufferView(data: outPtr.baseAddress!, channelCount: 6, frameCount: frames)],
                            slices: [slice],
                            currentGains: curPtr.baseAddress!,
                            targetGains: [1.0],
                            peaks: peakPtr.baseAddress!,
                            rampFrames: 1
                        )
                    }
                }
            }
        }

        #expect(abs(outData[0] - 0.6) < 1e-5)
        #expect(abs(outData[1] - 0.6) < 1e-5)
        #expect(outData[2] == 0.0)
        #expect(outData[3] == 0.0)
        #expect(outData[4] == 0.0)
        #expect(outData[5] == 0.0)
    }

    @Test("Raw signal detection works even when muted and stays false on OS zero-fill")
    func rawSignalDetection() {
        var zeroIn = [Float](repeating: 0, count: 4)
        var liveIn: [Float] = [0, 0.25, 0, -0.25]
        var outData = [Float](repeating: 0, count: 4)
        var currentGains: [Float] = [0.0]
        var peaks: [Float] = [0.0]
        let slice = TapStreamSlice(tapIndex: 0, bufferStart: 0, bufferCount: 1, isNonInterleaved: false, channels: 2)

        let zeroResult = zeroIn.withUnsafeMutableBufferPointer { inPtr in
            outData.withUnsafeMutableBufferPointer { outPtr in
                currentGains.withUnsafeMutableBufferPointer { curPtr in
                    peaks.withUnsafeMutableBufferPointer { peakPtr in
                        DSPMixer.mix(
                            inputs: [AudioBufferView(data: inPtr.baseAddress!, channelCount: 2, frameCount: 2)],
                            outputs: [AudioBufferView(data: outPtr.baseAddress!, channelCount: 2, frameCount: 2)],
                            slices: [slice],
                            currentGains: curPtr.baseAddress!,
                            targetGains: [0.0],
                            peaks: peakPtr.baseAddress!,
                            rampFrames: 1
                        )
                    }
                }
            }
        }
        #expect(zeroResult == false)

        let liveResult = liveIn.withUnsafeMutableBufferPointer { inPtr in
            outData.withUnsafeMutableBufferPointer { outPtr in
                currentGains.withUnsafeMutableBufferPointer { curPtr in
                    peaks.withUnsafeMutableBufferPointer { peakPtr in
                        DSPMixer.mix(
                            inputs: [AudioBufferView(data: inPtr.baseAddress!, channelCount: 2, frameCount: 2)],
                            outputs: [AudioBufferView(data: outPtr.baseAddress!, channelCount: 2, frameCount: 2)],
                            slices: [slice],
                            currentGains: curPtr.baseAddress!,
                            targetGains: [0.0],
                            peaks: peakPtr.baseAddress!,
                            rampFrames: 1
                        )
                    }
                }
            }
        }
        #expect(liveResult == true)
        #expect(outData.allSatisfy { $0 == 0 })
    }

    @Test("Multi-app summation is soft-limited without exceeding [-1, 1]")
    func multiAppSoftLimit() {
        var inA: [Float] = [0.9, 0.9]
        var inB: [Float] = [0.9, 0.9]
        var outData = [Float](repeating: 0, count: 2)
        var currentGains: [Float] = [1.0, 1.0]
        var peaks: [Float] = [0.0, 0.0]
        let slices = [
            TapStreamSlice(tapIndex: 0, bufferStart: 0, bufferCount: 1, isNonInterleaved: false, channels: 2),
            TapStreamSlice(tapIndex: 1, bufferStart: 1, bufferCount: 1, isNonInterleaved: false, channels: 2)
        ]

        inA.withUnsafeMutableBufferPointer { aPtr in
            inB.withUnsafeMutableBufferPointer { bPtr in
                outData.withUnsafeMutableBufferPointer { outPtr in
                    currentGains.withUnsafeMutableBufferPointer { curPtr in
                        peaks.withUnsafeMutableBufferPointer { peakPtr in
                            _ = DSPMixer.mix(
                                inputs: [
                                    AudioBufferView(data: aPtr.baseAddress!, channelCount: 2, frameCount: 1),
                                    AudioBufferView(data: bPtr.baseAddress!, channelCount: 2, frameCount: 1)
                                ],
                                outputs: [AudioBufferView(data: outPtr.baseAddress!, channelCount: 2, frameCount: 1)],
                                slices: slices,
                                currentGains: curPtr.baseAddress!,
                                targetGains: [1.0, 1.0],
                                peaks: peakPtr.baseAddress!,
                                rampFrames: 1
                            )
                        }
                    }
                }
            }
        }

        #expect(outData[0] <= 1.0 && outData[0] > 0.95)
        #expect(outData[1] <= 1.0 && outData[1] > 0.95)
    }

    @Test("Multi-callback ramp spans full rampFrames even on small 2-frame IO buffers")
    func multiCallbackSmallBufferRamp() {
        var inData: [Float] = [1, 1, 1, 1]
        var out1 = [Float](repeating: 0, count: 4)
        var out2 = [Float](repeating: 0, count: 4)
        var currentGains: [Float] = [0.0]
        var lastTargets: [Float] = [0.0]
        var remaining: [Int] = [0]
        var peaks: [Float] = [0.0]
        let slice = TapStreamSlice(tapIndex: 0, bufferStart: 0, bufferCount: 1, isNonInterleaved: false, channels: 2)

        inData.withUnsafeMutableBufferPointer { inPtr in
            out1.withUnsafeMutableBufferPointer { o1 in
                out2.withUnsafeMutableBufferPointer { o2 in
                    currentGains.withUnsafeMutableBufferPointer { cur in
                        lastTargets.withUnsafeMutableBufferPointer { lt in
                            remaining.withUnsafeMutableBufferPointer { rem in
                                peaks.withUnsafeMutableBufferPointer { pk in
                                    _ = DSPMixer.mix(
                                        inputs: [AudioBufferView(data: inPtr.baseAddress!, channelCount: 2, frameCount: 2)],
                                        outputs: [AudioBufferView(data: o1.baseAddress!, channelCount: 2, frameCount: 2)],
                                        slices: [slice],
                                        currentGains: cur.baseAddress!,
                                        targetGains: [0.8],
                                        peaks: pk.baseAddress!,
                                        rampFrames: 4,
                                        lastTargetGains: lt.baseAddress!,
                                        rampRemaining: rem.baseAddress!
                                    )
                                    #expect(abs(cur[0] - 0.4) < 1e-5)
                                    #expect(rem[0] == 2)
                                    _ = DSPMixer.mix(
                                        inputs: [AudioBufferView(data: inPtr.baseAddress!, channelCount: 2, frameCount: 2)],
                                        outputs: [AudioBufferView(data: o2.baseAddress!, channelCount: 2, frameCount: 2)],
                                        slices: [slice],
                                        currentGains: cur.baseAddress!,
                                        targetGains: [0.8],
                                        peaks: pk.baseAddress!,
                                        rampFrames: 4,
                                        lastTargetGains: lt.baseAddress!,
                                        rampRemaining: rem.baseAddress!
                                    )
                                    #expect(abs(cur[0] - 0.8) < 1e-5)
                                    #expect(rem[0] == 0)
                                }
                            }
                        }
                    }
                }
            }
        }
        #expect(abs(out1[0] - 0.2) < 1e-5)
        #expect(abs(out1[2] - 0.4) < 1e-5)
        #expect(abs(out2[0] - 0.6) < 1e-5)
        #expect(abs(out2[2] - 0.8) < 1e-5)
    }
}
