import Testing
@testable import MixerCore

@Suite("VolumeCurve")
struct VolumeCurveTests {
    @Test("Quadratic perceptual taper maps key slider stops accurately")
    func perceptualCurveStops() {
        #expect(VolumeCurve.sliderToGain(0.0) == 0.0)
        #expect(abs(VolumeCurve.sliderToGain(0.5) - 0.25) < 1e-6)
        #expect(abs(VolumeCurve.decibels(forGain: VolumeCurve.sliderToGain(0.5)) - (-12.0412)) < 0.01)
        #expect(VolumeCurve.sliderToGain(1.0) == 1.0)
    }

    @Test("Boost extends linearly to 2.0x gain when enabled and clamps when disabled")
    func boostExtensionAndClamping() {
        #expect(VolumeCurve.sliderToGain(1.5, maxBoost: 1.0) == 1.0)
        #expect(abs(VolumeCurve.sliderToGain(1.5, maxBoost: 1.5) - 2.0) < 1e-6)
        #expect(abs(VolumeCurve.sliderToGain(1.25, maxBoost: 1.5) - 1.5) < 1e-6)
        #expect(VolumeCurve.sliderToGain(.nan, maxBoost: 1.5) == 0.0)
        #expect(VolumeCurve.sliderToGain(.infinity, maxBoost: 1.5) == 0.0)
        #expect(VolumeCurve.sliderToGain(-.infinity, maxBoost: 1.5) == 0.0)
    }

    @Test("Round-trip slider -> gain -> slider stays exact")
    func inverseRoundTrip() {
        for s: Float in [0.0, 0.1, 0.25, 0.5, 0.75, 1.0, 1.2, 1.5] {
            let g = VolumeCurve.sliderToGain(s, maxBoost: 1.5)
            let back = VolumeCurve.gainToSlider(g, maxBoost: 1.5)
            #expect(abs(back - s) < 1e-5)
        }
    }

    @Test("Soft limiter preserves clean range and prevents hard clipping")
    func softLimiterBounds() {
        #expect(VolumeCurve.softLimit(0.5) == 0.5)
        #expect(VolumeCurve.softLimit(-0.95) == -0.95)
        #expect(VolumeCurve.softLimit(3.5) <= 1.0)
        #expect(VolumeCurve.softLimit(3.5) > 0.99)
        #expect(VolumeCurve.softLimit(-3.5) >= -1.0)
        #expect(VolumeCurve.softLimit(-3.5) < -0.99)
        #expect(VolumeCurve.softLimit(.nan) == 0.0)
    }
}
