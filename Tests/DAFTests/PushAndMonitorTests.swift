import CoreAudio
import DAFEngine
import DAFProbe
import DAFShared
import Foundation
import Testing

/// Simulates the shared-memory path: the source's capture callbacks render straight into the
/// driver's loopback ring on the driver clock, a simulated Discord reads a mic slot every
/// 256 frames, and optionally a monitor renderer plays on a third clock.
struct PushSim {
    struct Config {
        var inRate = 48000.0
        var ppm = 0.0               // source clock vs host
        var inBlock = 512
        var jitterSeconds = 0.0005
        var seconds = 120.0
        var monitorRate = 44100.0
        var monitorPPM = 70.0       // monitor device clock vs host
        var monitorBlock = 512
        var monitorFrom: Double? = nil  // attach the monitor at this time
        var monitorChannel: UInt32 = 2  // of a 4-channel output
    }

    struct Result {
        var main = daf_engine_stats()
        var monitor = daf_engine_stats()
        var micGlitches: UInt64 = 0
        var micDropouts: UInt64 = 0
        var micSamples: UInt64 = 0
        var gapFramesAfterStart: UInt64 = 0
        var meanRatioPpm = 0.0
        var monitorGlitches: UInt64 = 0
        var monitorSamples: UInt64 = 0
        var monitorHz = 0.0
        var monitorOtherChannelsPeak: Float = 0
    }

    static let tps = 24_000_000.0

    static func run(_ cfg: Config) -> Result {
        var coreCfg = daf_core_config(in_channels: 6, in_rate: cfg.inRate, out_rate: 48000,
                                      max_out_frames: 4096, host_ticks_per_second: tps)
        let core = daf_core_create(&coreCfg)!
        defer { daf_core_destroy(core) }
        let ring = daf_vring_create()!
        defer { daf_vring_destroy(ring) }

        var params = daf_params()
        daf_params_clear(&params, 6)
        daf_params_set_slot_active(&params, 0, 1)
        daf_params_set_slot_active(&params, 1, 1)
        daf_params_set_gain(&params, 0, 0, 0, 1)
        daf_params_set_gain(&params, 0, 1, 0, 1)
        daf_params_set_gain(&params, 1, 0, 1, 1) // slot 1: a different input, not monitored
        daf_params_set_monitor(&params, 0b1, 1)
        daf_core_publish(core, &params)

        let toneHz = 997.0
        let physicalHz = toneHz * (1 + cfg.ppm * 1e-6)
        var mic = daf_tone_check()
        daf_tone_check_init(&mic, physicalHz, 48000, 0.5)
        // The monitor runs at its own (drifting) rate: in its sample units the tone is shifted.
        let monitorTrueRate = cfg.monitorRate * (1 + cfg.monitorPPM * 1e-6)
        var mon = daf_tone_check()
        daf_tone_check_init(&mon, physicalHz * cfg.monitorRate / monitorTrueRate, cfg.monitorRate, 0.5)

        let t0 = 1_000_000_000.0
        let anchor = UInt64(t0 - 0.5 * tps) // driver loaded earlier
        let tpfDriver = tps / 48000
        let tpfIn = tps / (cfg.inRate * (1 + cfg.ppm * 1e-6))
        let tpfMon = tps / monitorTrueRate
        var rng = XorShift(state: 0xDEADBEEF)

        let input = InterleavedBuffer(channels: 6, frames: cfg.inBlock)
        let monOut = InterleavedBuffer(channels: 4, frames: cfg.monitorBlock)
        var monitor: OpaquePointer?
        defer { if let monitor { daf_renderer_destroy(monitor) } }

        var inIndex = 0, readIndex = 0, monIndex = 0
        let readStart = Int((t0 - Double(anchor)) / tpfDriver / 256) + 200 // ~1 s in
        readIndex = readStart
        var result = Result()
        var gapBaseline: UInt64?
        var resyncsSeen: UInt64 = 0
        var skip = 0
        var ratioSum = 0.0, ratioN = 0.0
        var monSkip = 9600
        let end = t0 + cfg.seconds * tps
        var out = [Float](repeating: 0, count: 256 * 2)

        func inTime(_ k: Int) -> Double { t0 + Double((k + 1) * cfg.inBlock) * tpfIn + 0.0025 * tps + cfg.jitterSeconds * tps * abs(rng.unit()) }
        func readTime(_ j: Int) -> Double { Double(anchor) + Double((j + 1) * 256) * tpfDriver + 0.001 * tps }
        let monStart = t0 + (cfg.monitorFrom ?? .infinity) * tps
        func monTime(_ j: Int) -> Double { monStart + Double(j * cfg.monitorBlock) * tpfMon }

        var nextIn = inTime(0), nextRead = readTime(readIndex), nextMon = monTime(0)
        while min(nextIn, nextRead, nextMon) < end {
            if nextIn <= nextRead && nextIn <= nextMon {
                for f in 0..<cfg.inBlock {
                    let n = inIndex * cfg.inBlock + f
                    let v = Float(0.5 * sin(2 * .pi * toneHz * Double(n) / cfg.inRate))
                    input[f, 0] = v
                    input[f, 1] = Float(0.5 * sin(2 * .pi * 300 * Double(n) / cfg.inRate))
                    for c in 2..<6 { input[f, c] = 0 }
                }
                var ts = timeStamp(sample: Double(inIndex * cfg.inBlock),
                                   host: UInt64(t0 + Double(inIndex * cfg.inBlock) * tpfIn),
                                   rateScalar: tpfIn / (tps / cfg.inRate)) // actual / nominal ticks per frame
                daf_core_capture(core, &input.list, &ts)
                daf_core_push(core, ring, UInt64(nextIn), anchor, tpfDriver)
                inIndex += 1
                nextIn = inTime(inIndex)
            } else if nextRead <= nextMon {
                daf_vring_read(ring, 0, Int64(readIndex * 256), &out, 256)
                var st = daf_engine_stats()
                daf_core_get_stats(core, &st)
                if gapBaseline == nil && st.state == DAF_STATE_RUNNING.rawValue {
                    var vs = daf_vring_stats()
                    daf_vring_get_stats(ring, &vs)
                    gapBaseline = vs.gap_frames.0
                }
                if st.resyncs != resyncsSeen {
                    resyncsSeen = st.resyncs
                    skip = 4800
                    let g = mic.glitches, d = mic.dropouts, s = mic.samples
                    daf_tone_check_init(&mic, physicalHz, 48000, 0.5)
                    mic.glitches = g; mic.dropouts = d; mic.samples = s
                }
                if st.state == DAF_STATE_RUNNING.rawValue {
                    if skip > 0 { skip -= 256 } else { daf_tone_check_feed(&mic, out, 256, 2) }
                    if (nextRead - t0) / tps > 30 {
                        ratioSum += st.ratio_ppm
                        ratioN += 1
                    }
                }
                readIndex += 1
                nextRead = readTime(readIndex)
            } else {
                if monitor == nil {
                    var rc = daf_renderer_config(kind: DAF_SINK_MONITOR, out_rate: cfg.monitorRate,
                                                 max_out_frames: 4096, monitor_channel: cfg.monitorChannel)
                    monitor = daf_renderer_create(core, &rc)
                    daf_renderer_publish(monitor, &params)
                }
                let host = UInt64(nextMon + Double(cfg.monitorBlock) * tpfMon) // plays one block later
                var outTs = timeStamp(sample: Double(monIndex * cfg.monitorBlock), host: host,
                                      rateScalar: tpfMon / (tps / cfg.monitorRate))
                var nowTs = timeStamp(sample: 0, host: UInt64(nextMon), rateScalar: 1)
                daf_renderer_render(monitor, &monOut.list, &outTs, &nowTs)
                var ms = daf_engine_stats()
                daf_renderer_get_stats(monitor, &ms)
                if ms.state == DAF_STATE_RUNNING.rawValue {
                    if monSkip > 0 {
                        monSkip -= cfg.monitorBlock
                    } else {
                        let base = monOut.data + Int(cfg.monitorChannel)
                        daf_tone_check_feed(&mon, base, UInt32(cfg.monitorBlock), 4)
                        for f in 0..<cfg.monitorBlock {
                            for c in 0..<4 where c != Int(cfg.monitorChannel) && c != Int(cfg.monitorChannel) + 1 {
                                result.monitorOtherChannelsPeak = max(result.monitorOtherChannelsPeak, abs(monOut[f, c]))
                            }
                        }
                    }
                }
                monIndex += 1
                nextMon = monTime(monIndex)
            }
        }

        daf_core_get_stats(core, &result.main)
        if let monitor { daf_renderer_get_stats(monitor, &result.monitor) }
        var vs = daf_vring_stats()
        daf_vring_get_stats(ring, &vs)
        result.gapFramesAfterStart = vs.gap_frames.0 - (gapBaseline ?? 0)
        result.micGlitches = mic.glitches
        result.micDropouts = mic.dropouts
        result.micSamples = mic.samples
        result.meanRatioPpm = ratioN > 0 ? ratioSum / ratioN : .nan
        result.monitorGlitches = mon.glitches
        result.monitorSamples = mon.samples
        result.monitorHz = daf_tone_check_take_frequency(&mon, cfg.monitorRate)
        return result
    }
}

@Suite("Shared-memory push and live monitor")
struct PushAndMonitorTests {
    @Test(arguments: [-200.0, 0, 200])
    func pushModeKeepsTheMicRingFilledAndClean(ppm: Double) {
        let r = PushSim.run(.init(ppm: ppm, seconds: 120))
        #expect(r.main.resyncs == 1, "resyncs \(r.main.resyncs)")
        #expect(r.main.underruns == 0 && r.main.overruns == 0)
        #expect(r.gapFramesAfterStart == 0, "gap frames \(r.gapFramesAfterStart)")
        #expect(r.micGlitches == 0 && r.micDropouts == 0, "glitches \(r.micGlitches) dropouts \(r.micDropouts)")
        #expect(r.micSamples > 48000 * 100)
        #expect(abs(r.meanRatioPpm - ppm) < 1, "mean ratio \(r.meanRatioPpm) ppm")
    }

    @Test func pushModeConvertsA44kSource() {
        let r = PushSim.run(.init(inRate: 44100, ppm: 40, seconds: 90))
        #expect(r.main.resyncs == 1)
        #expect(r.gapFramesAfterStart == 0)
        #expect(r.micGlitches == 0 && r.micDropouts == 0)
    }

    @Test func monitorPlaysOnlyMonitoredSlotsOnItsOwnClock() {
        let r = PushSim.run(.init(ppm: 120, seconds: 90, monitorFrom: 20))
        // Attaching the monitor later must not disturb the virtual mic.
        #expect(r.main.resyncs == 1, "main resyncs \(r.main.resyncs)")
        #expect(r.micGlitches == 0 && r.gapFramesAfterStart == 0)
        #expect(r.monitor.resyncs == 1, "monitor resyncs \(r.monitor.resyncs)")
        #expect(r.monitor.underruns == 0 && r.monitor.overruns == 0)
        #expect(r.monitorGlitches == 0, "monitor glitches \(r.monitorGlitches)")
        #expect(r.monitorSamples > 44100 * 60)
        let expected = 997 * (1 + 120e-6) * 44100 / (44100 * (1 + 70e-6))
        #expect(abs(r.monitorHz - expected) < 0.01, "monitor tone \(r.monitorHz) vs \(expected)")
        // Slot 1 (not monitored) carries a 300 Hz tone; nothing may leak to other channels.
        #expect(r.monitorOtherChannelsPeak == 0)
    }
}
