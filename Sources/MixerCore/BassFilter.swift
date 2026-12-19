import Foundation

public struct BiquadCoefficients: Sendable, Equatable {
    public let b0: Float
    public let b1: Float
    public let b2: Float
    public let a1: Float
    public let a2: Float
    public let preTrim: Float

    public static let identity = BiquadCoefficients(
        b0: 1.0,
        b1: 0.0,
        b2: 0.0,
        a1: 0.0,
        a2: 0.0,
        preTrim: 1.0
    )

    public init(b0: Float, b1: Float, b2: Float, a1: Float, a2: Float, preTrim: Float) {
        self.b0 = b0
        self.b1 = b1
        self.b2 = b2
        self.a1 = a1
        self.a2 = a2
        self.preTrim = preTrim
    }
}

public struct BiquadChannelState: Sendable {
    public var z1: Float = 0
    public var z2: Float = 0

    public init(z1: Float = 0, z2: Float = 0) {
        self.z1 = z1
        self.z2 = z2
    }
}

/// Precomputes trig terms once per aggregate sample rate so real-time coefficient updates
/// use only arithmetic and `sqrt`/`pow` (zero `sin`/`cos` calls on the audio thread).
public struct BassFilterConfig: Sendable {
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
        slope: Double = 0.75,
        maxBoostDB: Double = 12.0,
        maxPreTrimDB: Double = 2.0
    ) {
        let safeRate = (sampleRate.isFinite && sampleRate > 8000) ? sampleRate : 48000.0
        let safeCutoff = max(20.0, min(cutoffHz.isFinite ? cutoffHz : 95.0, safeRate * 0.45))
        let w0 = 2.0 * Double.pi * safeCutoff / safeRate
        self.sampleRate = safeRate
        self.cutoffHz = safeCutoff
        self.slope = max(0.1, min(slope.isFinite ? slope : 0.75, 2.0))
        self.maxBoostDB = max(0.0, min(maxBoostDB.isFinite ? maxBoostDB : 12.0, 24.0))
        self.maxPreTrimDB = max(0.0, min(maxPreTrimDB.isFinite ? maxPreTrimDB : 2.0, 12.0))
        self.cosW0 = cos(w0)
        self.sinW0 = sin(w0)
    }

    /// Standard RBJ Audio EQ Cookbook low-shelf biquad normalized by `a0`.
    public func coefficients(forAmount amount: Float) -> BiquadCoefficients {
        let a: Float = amount.isFinite ? max(0, min(amount, 1.0)) : 0
        if a <= 0.001 {
            return .identity
        }
        let dBGain = Double(a) * maxBoostDB
        let A = pow(10.0, dBGain / 40.0)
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
        let preTrim = Float(pow(10.0, -(Double(a) * maxPreTrimDB) / 20.0))

        return BiquadCoefficients(
            b0: Float(rawB0 * invA0),
            b1: Float(rawB1 * invA0),
            b2: Float(rawB2 * invA0),
            a1: Float(rawA1 * invA0),
            a2: Float(rawA2 * invA0),
            preTrim: preTrim
        )
    }
}

public enum BassFilter {
    private static let chunkSize = 64
    private static let fullSweepSeconds = 0.055

    /// Applies smoothed low-shelf bass boost in-place across all output buffers.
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
        let maxSlewPerChunk = Float(max(0.001, Double(chunkSize) / (config.sampleRate * fullSweepSeconds)))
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

        var frameOffset = 0
        while frameOffset < maxFrames {
            let chunkEnd = min(maxFrames, frameOffset + chunkSize)

            // Smoothly slew current amount toward target so rapid drags produce zero clicks.
            let delta = safeTarget - currentAmount
            if abs(delta) <= maxSlewPerChunk {
                currentAmount = safeTarget
            } else {
                currentAmount += delta > 0 ? maxSlewPerChunk : -maxSlewPerChunk
            }

            if abs(currentAmount - cachedAmount) > 1e-4 {
                cachedAmount = currentAmount
                cachedCoefficients = config.coefficients(forAmount: currentAmount)
            }

            let coeffs = cachedCoefficients
            let preTrim = coeffs.preTrim
            let b0 = coeffs.b0
            let b1 = coeffs.b1
            let b2 = coeffs.b2
            let a1 = coeffs.a1
            let a2 = coeffs.a2

            var logicalCh = 0
            for outIdx in 0..<outputs.count {
                let buf = outputs[outIdx]
                guard buf.channelCount > 0, buf.frameCount > frameOffset else { continue }
                let channels = buf.channelCount
                let bufEnd = min(chunkEnd, buf.frameCount)
                let ptr = buf.data

                for ch in 0..<channels {
                    let stateIdx = logicalCh + ch
                    if stateIdx >= maxChannelStates { break }

                    var z1 = channelStates[stateIdx].z1
                    var z2 = channelStates[stateIdx].z2

                    var frame = frameOffset
                    while frame < bufEnd {
                        let sampleIdx = frame * channels + ch
                        let raw = ptr[sampleIdx]
                        let x: Float = raw.isFinite ? raw * preTrim : 0
                        let y = b0 * x + z1
                        z1 = b1 * x - a1 * y + z2
                        z2 = b2 * x - a2 * y
                        ptr[sampleIdx] = y
                        frame += 1
                    }

                    channelStates[stateIdx].z1 = VolumeCurve.flushDenormal(z1)
                    channelStates[stateIdx].z2 = VolumeCurve.flushDenormal(z2)
                }
                logicalCh += channels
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
}
