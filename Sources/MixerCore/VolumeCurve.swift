import Foundation

public enum VolumeCurve {
    public static let unitySlider: Float = 1.0
    public static let maxBoostSlider: Float = 1.5
    public static let softLimitThreshold: Float = 0.95

    /// Maps normalized slider position (`0...maxBoost`) to linear amplitude gain.
    /// In `0...1`, uses a quadratic perceptual taper (`0.5 -> 0.25 / -12 dB`).
    /// Above `1.0` (when boost is enabled), extends linearly up to `2.0x` (`+6 dB`) at `1.5`.
    public static func sliderToGain(_ slider: Float, maxBoost: Float = unitySlider) -> Float {
        let clampedMax = sanitize(maxBoost, fallback: unitySlider)
        let upper = max(unitySlider, min(clampedMax, maxBoostSlider))
        let s = max(0, min(sanitize(slider, fallback: 0), upper))
        if s <= unitySlider {
            return s * s
        }
        return unitySlider + (s - unitySlider) * 2.0
    }

    /// Exact inverse of `sliderToGain(_:maxBoost:)`.
    public static func gainToSlider(_ gain: Float, maxBoost: Float = unitySlider) -> Float {
        let clampedMax = sanitize(maxBoost, fallback: unitySlider)
        let upperSlider = max(unitySlider, min(clampedMax, maxBoostSlider))
        let maxGain = sliderToGain(upperSlider, maxBoost: upperSlider)
        let g = max(0, min(sanitize(gain, fallback: 0), maxGain))
        if g <= unitySlider {
            return g.squareRoot()
        }
        return unitySlider + (g - unitySlider) * 0.5
    }

    /// Formats a linear gain ratio as a decibel string.
    public static func decibels(forGain gain: Float) -> Float {
        let g = max(0, sanitize(gain, fallback: 0))
        if g <= 1e-5 { return -.infinity }
        return 20.0 * log10(g)
    }

    /// Passes samples inside `[-0.95, 0.95]` untouched and softly limits peaks into `(-1.0, 1.0)`
    /// using a `tanh` knee so summed or boosted audio never hard-clips.
    @inline(__always)
    public static func softLimit(_ sample: Float) -> Float {
        if !sample.isFinite { return 0 }
        let absVal = abs(sample)
        if absVal <= softLimitThreshold {
            return sample
        }
        let headroom: Float = 1.0 - softLimitThreshold // 0.05
        let excess = (absVal - softLimitThreshold) / headroom
        let compressed = softLimitThreshold + headroom * tanhf(min(excess, 20.0))
        return sample >= 0 ? min(compressed, 1.0) : max(-compressed, -1.0)
    }

    @inline(__always)
    public static func flushDenormal(_ sample: Float) -> Float {
        if !sample.isFinite || abs(sample) < 1e-15 { return 0 }
        return sample
    }

    @inline(__always)
    private static func sanitize(_ value: Float, fallback: Float) -> Float {
        value.isFinite ? value : fallback
    }
}
