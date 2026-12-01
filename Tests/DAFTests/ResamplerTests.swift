import DAFEngine
import Foundation
import Testing

@Suite("Polyphase sinc resampler")
struct ResamplerTests {
    /// Resamples `input` (one channel) by `ratio` input frames per output frame.
    func resample(_ input: [Float], ratio: Double, designRatio: Double, outFrames: Int) -> [Float] {
        var rs = daf_resampler()
        #expect(daf_resampler_init(&rs, designRatio) == 0)
        defer { daf_resampler_free(&rs) }
        let taps = Int(rs.taps)
        var kernel = [Float](repeating: 0, count: taps)
        var out = [Float](repeating: 0, count: outFrames)
        input.withUnsafeBufferPointer { x in
            for k in 0..<outFrames {
                let pos = Double(taps) + Double(k) * ratio
                let i = Int(pos)
                daf_resampler_kernel(&rs, pos - Double(i), &kernel)
                out[k] = daf_dot(kernel, x.baseAddress! + (i - taps / 2 + 1), UInt32(taps))
            }
        }
        return out
    }

    func sine(hz: Double, rate: Double, count: Int, amplitude: Double = 0.5) -> [Float] {
        (0..<count).map { Float(amplitude * sin(2 * .pi * hz * Double($0) / rate)) }
    }

    /// Least-squares fit of a sine at `hz`; returns (amplitude, THD+N in dB).
    func analyze(_ y: [Float], hz: Double, rate: Double, skip: Int) -> (Double, Double) {
        let w = 2 * Double.pi * hz / rate
        var ss = 0.0, cc = 0.0, sc = 0.0, ys = 0.0, yc = 0.0
        let range = skip..<(y.count - skip)
        for n in range {
            let s = sin(w * Double(n)), c = cos(w * Double(n)), v = Double(y[n])
            ss += s * s; cc += c * c; sc += s * c; ys += v * s; yc += v * c
        }
        let det = ss * cc - sc * sc
        let a = (ys * cc - yc * sc) / det
        let b = (yc * ss - ys * sc) / det
        var signal = 0.0, residual = 0.0
        for n in range {
            let fit = a * sin(w * Double(n)) + b * cos(w * Double(n))
            signal += fit * fit
            residual += (Double(y[n]) - fit) * (Double(y[n]) - fit)
        }
        return ((a * a + b * b).squareRoot(), 10 * log10(residual / signal))
    }

    @Test func nearUnityRatioIsClean() {
        let ratio = 1.000_123 // drift correction territory
        let x = sine(hz: 997, rate: 48000 * ratio, count: 60_000)
        let y = resample(x, ratio: ratio, designRatio: 1.0, outFrames: 48_000)
        let (amp, thdn) = analyze(y, hz: 997, rate: 48000, skip: 64)
        #expect(abs(amp - 0.5) < 0.001)
        #expect(thdn < -80, "THD+N \(thdn) dB")
    }

    @Test func upsampling44kTo48kKeepsFrequencyAndLevel() {
        let ratio = 44100.0 / 48000.0
        let x = sine(hz: 997, rate: 44100, count: 50_000)
        let y = resample(x, ratio: ratio, designRatio: ratio, outFrames: 48_000)
        let (amp, thdn) = analyze(y, hz: 997, rate: 48000, skip: 64)
        #expect(abs(amp - 0.5) < 0.001)
        #expect(thdn < -80, "THD+N \(thdn) dB")
    }

    @Test func downsampling96kTo48kRejectsContentAboveNyquist() {
        let ratio = 2.0
        let speech = sine(hz: 997, rate: 96000, count: 100_000)
        let y = resample(speech, ratio: ratio, designRatio: ratio, outFrames: 48_000)
        let (amp, thdn) = analyze(y, hz: 997, rate: 48000, skip: 64)
        #expect(abs(amp - 0.5) < 0.001)
        #expect(thdn < -80, "THD+N \(thdn) dB")

        let ultrasonic = sine(hz: 30_000, rate: 96000, count: 100_000)
        let z = resample(ultrasonic, ratio: ratio, designRatio: ratio, outFrames: 48_000)
        let peak = z[200..<(z.count - 200)].map { abs($0) }.max() ?? 1
        #expect(20 * log10(Double(peak) / 0.5) < -70, "30 kHz leaks at \(20 * log10(Double(peak) / 0.5)) dB")
    }

    @Test func dcGainIsUnityForEveryPhase() {
        var rs = daf_resampler()
        #expect(daf_resampler_init(&rs, 1.0) == 0)
        defer { daf_resampler_free(&rs) }
        var kernel = [Float](repeating: 0, count: Int(rs.taps))
        for i in 0..<1000 {
            daf_resampler_kernel(&rs, Double(i) / 1000, &kernel)
            #expect(abs(kernel.reduce(0, +) - 1) < 1e-5)
        }
    }
}
