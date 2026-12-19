import Foundation

/// Configuration for the stereo-linked feedforward peak limiter modeled after
/// `arxiv-audio-drc` (`p.2`, Eq. 1-11) in the pure-limiting regime (`p = 1`, `R -> inf`).
public struct OutputLimiterConfig: Sendable, Equatable {
    private static let log2Of10 = 3.32192809488736234787

    public let sampleRate: Double
    public let threshold: Double
    public let betaAtt: Double
    public let betaRel: Double
    public let gammaAtt: Double
    public let gammaRel: Double

    public init(
        sampleRate: Double,
        thresholdDB: Double = -0.6,
        envelopeAttackSeconds: Double = 0.0003,
        envelopeReleaseSeconds: Double = 0.150,
        gainAttackSeconds: Double = 0.0004,
        gainReleaseSeconds: Double = 0.120
    ) {
        let safeRate = (sampleRate.isFinite && sampleRate > 8000) ? sampleRate : 48000.0
        let safeThresholdDB = thresholdDB.isFinite ? max(-24.0, min(thresholdDB, 0.0)) : -0.6
        let safeEnvAtt = max(0.00005, envelopeAttackSeconds.isFinite ? envelopeAttackSeconds : 0.0003)
        let safeEnvRel = max(0.005, envelopeReleaseSeconds.isFinite ? envelopeReleaseSeconds : 0.150)
        let safeGainAtt = max(0.00005, gainAttackSeconds.isFinite ? gainAttackSeconds : 0.0004)
        let safeGainRel = max(0.005, gainReleaseSeconds.isFinite ? gainReleaseSeconds : 0.120)

        self.sampleRate = safeRate
        self.threshold = exp2((safeThresholdDB / 20.0) * Self.log2Of10)
        self.betaAtt = 1.0 - exp(-2.2 / (safeRate * safeEnvAtt))
        self.betaRel = 1.0 - exp(-2.2 / (safeRate * safeEnvRel))
        self.gammaAtt = 1.0 - exp(-2.2 / (safeRate * safeGainAtt))
        self.gammaRel = 1.0 - exp(-2.2 / (safeRate * safeGainRel))
    }
}

public struct OutputLimiterState: Sendable {
    public var envelope: Double = 0.0
    public var gain: Double = 1.0

    public init(envelope: Double = 0.0, gain: Double = 1.0) {
        self.envelope = envelope
        self.gain = gain
    }
}

public enum OutputLimiter {
    /// Applies stereo-linked feedforward peak limiting in-place across all output buffers.
    /// Zero allocations, zero locks, zero `pow`/`exp`/`log` calls in the render loop.
    /// Audio strictly below `config.threshold` is left bit-exact untouched when gain is unity.
    public static func processOutputs(
        outputs: UnsafeBufferPointer<AudioBufferView>,
        config: OutputLimiterConfig,
        state: inout OutputLimiterState
    ) {
        var maxFrames = 0
        for outIdx in 0..<outputs.count {
            let buf = outputs[outIdx]
            if buf.channelCount > 0 && buf.frameCount > maxFrames {
                maxFrames = buf.frameCount
            }
        }
        guard maxFrames > 0 else { return }

        let threshold = config.threshold
        let betaAtt = config.betaAtt
        let betaRel = config.betaRel
        let oneMinusBetaAtt = 1.0 - betaAtt
        let oneMinusBetaRel = 1.0 - betaRel
        let gammaAtt = config.gammaAtt
        let gammaRel = config.gammaRel
        let oneMinusGammaAtt = 1.0 - gammaAtt
        let oneMinusGammaRel = 1.0 - gammaRel

        var env = state.envelope.isFinite ? max(0.0, state.envelope) : 0.0
        var gain = state.gain.isFinite ? max(0.0, min(state.gain, 1.0)) : 1.0

        var frame = 0
        while frame < maxFrames {
            // Stereo-linked peak detection across every output buffer and channel for this frame.
            var framePeak: Double = 0.0
            for outIdx in 0..<outputs.count {
                let buf = outputs[outIdx]
                guard buf.channelCount > 0, frame < buf.frameCount else { continue }
                let chCount = buf.channelCount
                let base = frame * chCount
                let ptr = buf.data
                var ch = 0
                while ch < chCount {
                    let s = ptr[base + ch]
                    if s.isFinite {
                        let a = Double(abs(s))
                        if a > framePeak {
                            framePeak = a
                        }
                    }
                    ch += 1
                }
            }

            // Fast transparent bypass: leave samples bit-exact when below threshold and recovered.
            if framePeak <= threshold && env <= threshold && gain >= 0.999999 {
                env = env * oneMinusBetaRel
                if env < 1e-30 { env = 0.0 }
                gain = 1.0
                frame += 1
                continue
            }

            if framePeak > env {
                env = betaAtt * framePeak + oneMinusBetaAtt * env
            } else {
                env = betaRel * framePeak + oneMinusBetaRel * env
            }

            let fc: Double = env > threshold ? (threshold / env) : 1.0
            if fc < gain {
                gain = gammaAtt * fc + oneMinusGammaAtt * gain
            } else {
                gain = gammaRel * fc + oneMinusGammaRel * gain
            }

            let gFloat = Float(gain)
            for outIdx in 0..<outputs.count {
                let buf = outputs[outIdx]
                guard buf.channelCount > 0, frame < buf.frameCount else { continue }
                let chCount = buf.channelCount
                let base = frame * chCount
                let ptr = buf.data
                var ch = 0
                while ch < chCount {
                    ptr[base + ch] *= gFloat
                    ch += 1
                }
            }

            frame += 1
        }

        state.envelope = (!env.isFinite || env < 1e-30) ? 0.0 : env
        state.gain = (!gain.isFinite) ? 1.0 : max(0.0, min(gain, 1.0))
    }
}
