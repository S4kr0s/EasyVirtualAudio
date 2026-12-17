import CoreAudio
import DAFEngine
import DAFProbe
import Foundation
import Testing

/// Event-driven simulation of the source device and the feeder device with independent clocks,
/// driving the real realtime code (daf_core_capture / daf_core_render).
struct ClockSim {
    struct Config {
        var inRate = 48000.0
        var ppm = 0.0               // source clock deviation from nominal
        var inBlock = 512
        var outBlock = 256
        var jitterSeconds = 0.0     // callback timing jitter (not timestamps)
        var timestampJitterTicks = 0.0
        var seconds = 120.0
        var inChannels = 6
        var rateScalarValid = true
        var stallAt: Double? = nil  // source stops delivering for `stallDuration`
        var stallDuration = 0.2
        var toneHz = 997.0
    }

    struct Result {
        var stats = daf_engine_stats()
        var glitches: UInt64 = 0
        var dropouts: UInt64 = 0
        var maxErrorAfterSettle = 0.0
        var measuredHz = 0.0
        var resyncs: UInt64 = 0
        var samples: UInt64 = 0
        var meanRatioPpm = 0.0      // after settling
        var ratioStdPpm = 0.0
    }

    static let ticksPerSecond = 24_000_000.0

    static func run(_ cfg: Config, settle: Double = 30) -> Result {
        let outRate = 48000.0
        var coreCfg = daf_core_config(
            in_channels: UInt32(cfg.inChannels), in_rate: cfg.inRate, out_rate: outRate,
            max_out_frames: 4096, host_ticks_per_second: ticksPerSecond)
        let core = daf_core_create(&coreCfg)!
        defer { daf_core_destroy(core) }

        var params = daf_params()
        daf_params_clear(&params, UInt32(cfg.inChannels))
        daf_params_set_slot_active(&params, 0, 1)
        daf_params_set_gain(&params, 0, 0, 0, 1)
        daf_params_set_gain(&params, 0, 1, 0, 1)
        daf_core_publish(core, &params)

        let check = UnsafeMutablePointer<daf_tone_check>.allocate(capacity: 1)
        defer { check.deallocate() }
        // The tone is generated at the source's nominal rate but its clock runs ppm fast,
        // so physically (and at the 48 kHz output) it is toneHz * (1 + ppm).
        let trueInRate = cfg.inRate * (1 + cfg.ppm * 1e-6)
        let physicalHz = cfg.toneHz * (1 + cfg.ppm * 1e-6)
        daf_tone_check_init(check, physicalHz, outRate, 0.5)

        let tpfIn = ticksPerSecond / trueInRate
        let tpfOut = ticksPerSecond / outRate
        let inLatency = 0.0025 * ticksPerSecond   // capture -> callback
        let outLead = Double(cfg.outBlock) * tpfOut // callback -> presentation
        let t0 = 1_000_000_000.0

        let input = InterleavedBuffer(channels: cfg.inChannels, frames: cfg.inBlock)
        let output = InterleavedBuffer(channels: 16, frames: cfg.outBlock)
        var rng = XorShift(state: 0x9E3779B97F4A7C15)

        var inIndex = 0, outIndex = 0
        var toneSample = 0
        var result = Result()
        let endTicks = t0 + cfg.seconds * ticksPerSecond
        var resyncsSeen: UInt64 = 0
        var skipFrames = 0
        var ratioSum = 0.0, ratioSq = 0.0, ratioN = 0.0

        func inCallbackTime(_ k: Int) -> Double {
            t0 + Double((k + 1) * cfg.inBlock) * tpfIn + inLatency + cfg.jitterSeconds * ticksPerSecond * abs(rng.unit())
        }
        func outCallbackTime(_ j: Int) -> Double {
            t0 + 0.05 * ticksPerSecond + Double(j * cfg.outBlock) * tpfOut - outLead
                + cfg.jitterSeconds * ticksPerSecond * abs(rng.unit())
        }
        var nextIn = inCallbackTime(0)
        var nextOut = outCallbackTime(0)

        while min(nextIn, nextOut) < endTicks {
            if nextIn <= nextOut {
                let captureStart = t0 + Double(inIndex * cfg.inBlock) * tpfIn
                let stalled = cfg.stallAt.map { s in
                    let t = (captureStart - t0) / ticksPerSecond
                    return t >= s && t < s + cfg.stallDuration
                } ?? false
                if !stalled {
                    for f in 0..<cfg.inBlock {
                        let v = Float(0.5 * sin(2 * .pi * cfg.toneHz * Double(toneSample + f) / cfg.inRate))
                        for c in 0..<cfg.inChannels { input[f, c] = c == 0 ? v : 0.01 }
                    }
                    var ts = timeStamp(
                        sample: Double(inIndex * cfg.inBlock),
                        host: UInt64(captureStart + cfg.timestampJitterTicks * rng.unit()),
                        rateScalar: 1 / (1 + cfg.ppm * 1e-6))
                    if !cfg.rateScalarValid { ts.mFlags.remove(.rateScalarValid) }
                    daf_core_capture(core, &input.list, &ts)
                }
                toneSample += cfg.inBlock
                inIndex += 1
                nextIn = inCallbackTime(inIndex)
            } else {
                let presentation = t0 + 0.05 * ticksPerSecond + Double(outIndex * cfg.outBlock) * tpfOut
                var outTs = timeStamp(sample: Double(outIndex * cfg.outBlock), host: UInt64(presentation), rateScalar: 1)
                var nowTs = timeStamp(sample: 0, host: UInt64(nextOut), rateScalar: 1)
                daf_core_render(core, &output.list, &outTs, &nowTs)

                var st = daf_engine_stats()
                daf_core_get_stats(core, &st)
                if st.resyncs != resyncsSeen {
                    // Each resync fades in from silence; don't count the fade as a glitch.
                    resyncsSeen = st.resyncs
                    skipFrames = 4800
                    var fresh = daf_tone_check()
                    daf_tone_check_init(&fresh, physicalHz, outRate, 0.5)
                    fresh.glitches = check.pointee.glitches
                    fresh.dropouts = check.pointee.dropouts
                    fresh.samples = check.pointee.samples
                    check.pointee = fresh
                }
                if st.state == DAF_STATE_RUNNING.rawValue {
                    if skipFrames > 0 {
                        skipFrames -= cfg.outBlock
                    } else {
                        daf_tone_check_feed(check, output.data, UInt32(cfg.outBlock), 16)
                    }
                    let t = (presentation - t0) / ticksPerSecond
                    if t > settle {
                        result.maxErrorAfterSettle = max(result.maxErrorAfterSettle, abs(st.latency_error))
                        ratioSum += st.ratio_ppm
                        ratioSq += st.ratio_ppm * st.ratio_ppm
                        ratioN += 1
                    }
                } else if (presentation - t0) / ticksPerSecond > 1 {
                    // Silence while the source is healthy counts as a dropout.
                    if cfg.stallAt == nil { result.dropouts += 1 }
                }
                outIndex += 1
                nextOut = outCallbackTime(outIndex)
            }
        }

        daf_core_get_stats(core, &result.stats)
        result.glitches = check.pointee.glitches
        result.dropouts += check.pointee.dropouts
        result.samples = check.pointee.samples
        result.measuredHz = daf_tone_check_take_frequency(check, outRate)
        result.resyncs = result.stats.resyncs
        if ratioN > 0 {
            result.meanRatioPpm = ratioSum / ratioN
            result.ratioStdPpm = max(0, ratioSq / ratioN - result.meanRatioPpm * result.meanRatioPpm).squareRoot()
        }
        return result
    }
}

@Suite("Realtime core with simulated clocks")
struct CoreSimulationTests {
    static let drifts: [Double] = [-200, -50, 0, 50, 200]

    @Test(arguments: drifts)
    func locksAndStaysCleanUnderDrift(ppm: Double) {
        let r = ClockSim.run(.init(ppm: ppm, jitterSeconds: 0.0005, timestampJitterTicks: 2400, seconds: 180))
        #expect(r.resyncs == 1, "resyncs \(r.resyncs)")
        #expect(r.stats.underruns == 0 && r.stats.overruns == 0)
        #expect(r.glitches == 0, "glitches \(r.glitches)")
        #expect(r.dropouts == 0, "dropouts \(r.dropouts)")
        #expect(r.maxErrorAfterSettle < 32, "max latency error \(r.maxErrorAfterSettle)")
        #expect(abs(r.meanRatioPpm - ppm) < 1, "mean ratio \(r.meanRatioPpm) ppm vs \(ppm)")
        #expect(r.ratioStdPpm < 2, "ratio jitter \(r.ratioStdPpm) ppm")
        #expect(r.stats.locked == 1)
    }

    @Test(arguments: [(64, 128), (512, 480), (512, 1024), (4096, 256), (256, 512)])
    func handlesMismatchedBlockSizes(blocks: (Int, Int)) {
        let r = ClockSim.run(.init(ppm: 80, inBlock: blocks.0, outBlock: blocks.1, jitterSeconds: 0.0005, seconds: 120))
        #expect(r.resyncs == 1, "resyncs \(r.resyncs)")
        #expect(r.glitches == 0, "glitches \(r.glitches)")
        #expect(r.maxErrorAfterSettle < 32, "max latency error \(r.maxErrorAfterSettle)")
    }

    @Test func convertsOtherSourceRates() {
        for rate in [44100.0, 96000.0] {
            let r = ClockSim.run(.init(inRate: rate, ppm: 30, seconds: 90))
            #expect(r.resyncs == 1, "\(rate): resyncs \(r.resyncs)")
            #expect(r.glitches == 0, "\(rate): glitches \(r.glitches)")
            #expect(abs(r.measuredHz - 997 * (1 + 30e-6)) < 0.01, "\(rate): \(r.measuredHz) Hz")
        }
    }

    @Test func worksWithoutRateScalars() {
        let r = ClockSim.run(.init(ppm: 100, seconds: 300, rateScalarValid: false), settle: 200)
        #expect(r.resyncs == 1, "resyncs \(r.resyncs)")
        #expect(r.glitches == 0, "glitches \(r.glitches)")
        #expect(r.maxErrorAfterSettle < 32, "max latency error \(r.maxErrorAfterSettle)")
    }

    @Test func sourceStallCausesExactlyOneRecovery() {
        let r = ClockSim.run(.init(ppm: 50, seconds: 60, stallAt: 20, stallDuration: 0.2))
        // The stall shows up as one underrun (data ran out) and/or one stall (source silent),
        // followed by exactly one resync once the source delivers again.
        #expect(r.stats.underruns <= 1 && r.stats.stalls <= 1, "under \(r.stats.underruns) stalls \(r.stats.stalls)")
        #expect(r.stats.underruns + r.stats.stalls >= 1)
        #expect(r.resyncs == 2, "resyncs \(r.resyncs)")
        #expect(r.glitches == 0, "glitches after recovery \(r.glitches)")
        #expect(r.maxErrorAfterSettle < 32, "max latency error \(r.maxErrorAfterSettle)")
    }
}
