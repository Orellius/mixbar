import Foundation

public struct BiquadCoefficients: Sendable, Equatable {
    public let b0: Double
    public let b1: Double
    public let b2: Double
    public let a1: Double
    public let a2: Double
    public let preTrim: Double

    public static let identity = BiquadCoefficients(
        b0: 1.0,
        b1: 0.0,
        b2: 0.0,
        a1: 0.0,
        a2: 0.0,
        preTrim: 1.0
    )

    public init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double, preTrim: Double) {
        self.b0 = b0
        self.b1 = b1
        self.b2 = b2
        self.a1 = a1
        self.a2 = a2
        self.preTrim = preTrim
    }
}

public struct BiquadChannelState: Sendable {
    public var z1: Double = 0.0
    public var z2: Double = 0.0

    public init(z1: Double = 0.0, z2: Double = 0.0) {
        self.z1 = z1
        self.z2 = z2
    }
}

/// Precomputes trig terms once per aggregate sample rate so real-time coefficient updates
/// use only arithmetic and `sqrt`/`exp2` (zero `sin`/`cos` calls on the audio thread).
public struct BassFilterConfig: Sendable {
    private static let log2Of10 = 3.32192809488736234787

    public let sampleRate: Double
    public let cutoffHz: Double
    public let slope: Double
    public let maxBoostDB: Double
    public let maxPreTrimDB: Double
    private let cosW0: Double
    private let sinW0: Double

    public init(
        sampleRate: Double,
        cutoffHz: Double = 95.0,
        slope: Double = 1.0,
        maxBoostDB: Double = 12.0,
        maxPreTrimDB: Double = 0.0
    ) {
        let safeRate = (sampleRate.isFinite && sampleRate > 8000) ? sampleRate : 48000.0
        let safeCutoff = max(20.0, min(cutoffHz.isFinite ? cutoffHz : 95.0, safeRate * 0.45))
        let w0 = 2.0 * Double.pi * safeCutoff / safeRate
        self.sampleRate = safeRate
        self.cutoffHz = safeCutoff
        self.slope = max(0.1, min(slope.isFinite ? slope : 1.0, 2.0))
        self.maxBoostDB = max(0.0, min(maxBoostDB.isFinite ? maxBoostDB : 12.0, 24.0))
        self.maxPreTrimDB = max(0.0, min(maxPreTrimDB.isFinite ? maxPreTrimDB : 0.0, 12.0))
        self.cosW0 = cos(w0)
        self.sinW0 = sin(w0)
    }

    /// Standard RBJ Audio EQ Cookbook low-shelf biquad normalized by `a0` in `Double` precision.
    public func coefficients(forAmount amount: Float) -> BiquadCoefficients {
        let a: Float = amount.isFinite ? max(0, min(amount, 1.0)) : 0
        if a <= 0.001 {
            return .identity
        }
        let dBGain = Double(a) * maxBoostDB
        let A = exp2((dBGain / 40.0) * Self.log2Of10)
        let alphaTerm = (A + 1.0 / A) * (1.0 / slope - 1.0) + 2.0
        let alpha = (sinW0 / 2.0) * sqrt(max(0.0, alphaTerm))
        let twoSqrtAAlpha = 2.0 * sqrt(A) * alpha

        let rawB0 = A * ((A + 1.0) - (A - 1.0) * cosW0 + twoSqrtAAlpha)
        let rawB1 = 2.0 * A * ((A - 1.0) - (A + 1.0) * cosW0)
        let rawB2 = A * ((A + 1.0) - (A - 1.0) * cosW0 - twoSqrtAAlpha)
        let rawA0 = (A + 1.0) + (A - 1.0) * cosW0 + twoSqrtAAlpha
        let rawA1 = -2.0 * ((A - 1.0) + (A + 1.0) * cosW0)
        let rawA2 = (A + 1.0) + (A - 1.0) * cosW0 - twoSqrtAAlpha

        guard rawA0.isFinite, abs(rawA0) > 1e-12 else { return .identity }
        let invA0 = 1.0 / rawA0
        let preTrim = maxPreTrimDB > 0.0
            ? exp2((-(Double(a) * maxPreTrimDB) / 20.0) * Self.log2Of10)
            : 1.0

        return BiquadCoefficients(
            b0: rawB0 * invA0,
            b1: rawB1 * invA0,
            b2: rawB2 * invA0,
            a1: rawA1 * invA0,
            a2: rawA2 * invA0,
            preTrim: preTrim
        )
    }
}

public enum BassFilter {
    private static let controlBlockSeconds = 0.0005
    private static let smoothingTauSeconds = 0.025

    /// Applies exponentially smoothed, per-sample interpolated `Double`-precision low-shelf
    /// bass boost in-place across all output buffers.
    /// Guarantees bit-exact bypass when both target and current amounts are `<= 0.001`.
    public static func processOutputs(
        outputs: UnsafeBufferPointer<AudioBufferView>,
        config: BassFilterConfig,
        targetAmount: Float,
        currentAmount: inout Float,
        cachedAmount: inout Float,
        cachedCoefficients: inout BiquadCoefficients,
        channelStates: UnsafeMutablePointer<BiquadChannelState>,
        maxChannelStates: Int
    ) {
        if !currentAmount.isFinite { currentAmount = 0 }
        let safeTarget: Float = targetAmount.isFinite ? max(0, min(targetAmount, 1.0)) : 0
        if safeTarget <= 0.001 && currentAmount <= 0.001 {
            if currentAmount != 0 || cachedAmount != 0 {
                currentAmount = 0
                cachedAmount = 0
                cachedCoefficients = .identity
                for i in 0..<max(0, maxChannelStates) {
                    channelStates[i] = BiquadChannelState()
                }
            }
            return
        }

        // Determine frame count across outputs (all output buffers in an IO callback share frameCount).
        var maxFrames = 0
        for outIdx in 0..<outputs.count {
            let buf = outputs[outIdx]
            if buf.channelCount > 0 && buf.frameCount > maxFrames {
                maxFrames = buf.frameCount
            }
        }
        guard maxFrames > 0, maxChannelStates > 0 else { return }

        let blockSize = max(16, min(256, Int((config.sampleRate * controlBlockSeconds).rounded())))

        var frameOffset = 0
        while frameOffset < maxFrames {
            let chunkEnd = min(maxFrames, frameOffset + blockSize)
            let n = chunkEnd - frameOffset

            // One-pole exponential smoothing normalized to sample rate (arXiv:2411.04337 Eq. 9-10).
            let alpha = 1.0 - exp(-2.2 * Double(n) / (config.sampleRate * smoothingTauSeconds))
            var nextAmount = currentAmount + Float(alpha) * (safeTarget - currentAmount)
            if abs(safeTarget - nextAmount) <= 1e-5 {
                nextAmount = safeTarget
            }

            let startCoeffs = cachedCoefficients
            let recomputed = abs(nextAmount - cachedAmount) > 1e-6
            let endCoeffs: BiquadCoefficients
            if recomputed {
                endCoeffs = config.coefficients(forAmount: nextAmount)
            } else {
                endCoeffs = startCoeffs
            }

            // Linear interpolation between two stable biquad denominators (a1, a2) stays strictly
            // inside the convex Schur-Cohn stability triangle.
            let isRamping = (startCoeffs != endCoeffs)
            let invN = 1.0 / Double(n)
            let db0 = (endCoeffs.b0 - startCoeffs.b0) * invN
            let db1 = (endCoeffs.b1 - startCoeffs.b1) * invN
            let db2 = (endCoeffs.b2 - startCoeffs.b2) * invN
            let da1 = (endCoeffs.a1 - startCoeffs.a1) * invN
            let da2 = (endCoeffs.a2 - startCoeffs.a2) * invN
            let dPreTrim = (endCoeffs.preTrim - startCoeffs.preTrim) * invN

            var logicalCh = 0
            for outIdx in 0..<outputs.count {
                let buf = outputs[outIdx]
                let channels = buf.channelCount
                guard channels > 0 else { continue }
                defer { logicalCh += channels }
                guard buf.frameCount > frameOffset else { continue }
                let bufEnd = min(chunkEnd, buf.frameCount)
                let ptr = buf.data

                for ch in 0..<channels {
                    let stateIdx = logicalCh + ch
                    if stateIdx >= maxChannelStates { break }

                    var z1 = channelStates[stateIdx].z1
                    var z2 = channelStates[stateIdx].z2

                    if isRamping {
                        var b0 = startCoeffs.b0
                        var b1 = startCoeffs.b1
                        var b2 = startCoeffs.b2
                        var a1 = startCoeffs.a1
                        var a2 = startCoeffs.a2
                        var preTrim = startCoeffs.preTrim

                        var frame = frameOffset
                        while frame < bufEnd {
                            b0 += db0
                            b1 += db1
                            b2 += db2
                            a1 += da1
                            a2 += da2
                            preTrim += dPreTrim

                            let sampleIdx = frame * channels + ch
                            let raw = ptr[sampleIdx]
                            let x: Double = raw.isFinite ? Double(raw) * preTrim : 0.0
                            let y = b0 * x + z1
                            z1 = b1 * x - a1 * y + z2
                            z2 = b2 * x - a2 * y
                            ptr[sampleIdx] = Float(y)
                            frame += 1
                        }
                    } else {
                        let b0 = endCoeffs.b0
                        let b1 = endCoeffs.b1
                        let b2 = endCoeffs.b2
                        let a1 = endCoeffs.a1
                        let a2 = endCoeffs.a2
                        let preTrim = endCoeffs.preTrim

                        var frame = frameOffset
                        while frame < bufEnd {
                            let sampleIdx = frame * channels + ch
                            let raw = ptr[sampleIdx]
                            let x: Double = raw.isFinite ? Double(raw) * preTrim : 0.0
                            let y = b0 * x + z1
                            z1 = b1 * x - a1 * y + z2
                            z2 = b2 * x - a2 * y
                            ptr[sampleIdx] = Float(y)
                            frame += 1
                        }
                    }

                    channelStates[stateIdx].z1 = flushDenormalDouble(z1)
                    channelStates[stateIdx].z2 = flushDenormalDouble(z2)
                }
            }

            currentAmount = nextAmount
            if recomputed {
                cachedAmount = nextAmount
                cachedCoefficients = endCoeffs
            }
            frameOffset = chunkEnd
        }

        // If we just settled down to bypass at the end of this callback, clear state cleanly.
        if safeTarget <= 0.001 && currentAmount <= 0.001 {
            currentAmount = 0
            cachedAmount = 0
            cachedCoefficients = .identity
            for i in 0..<maxChannelStates {
                channelStates[i] = BiquadChannelState()
            }
        }
    }

    @inline(__always)
    private static func flushDenormalDouble(_ value: Double) -> Double {
        if !value.isFinite || abs(value) < 1e-30 { return 0.0 }
        return value
    }
}
