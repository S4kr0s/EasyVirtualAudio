import CoreAudio
import DAFCore
import DAFEngine
import DAFShared
import Foundation
import Testing

@Suite("Routing model and gain matrix")
struct RoutingTests {
    @Test func balancePanLawKeepsCentreAtUnity() {
        #expect(ParamsBuilder.panGains(0) == (1, 1))
        #expect(ParamsBuilder.panGains(-1) == (1, 0))
        #expect(ParamsBuilder.panGains(1) == (0, 1))
        let (l, r) = ParamsBuilder.panGains(0.5)
        #expect(l == 0.5 && r == 1)
    }

    @Test func gainsCombineCellMasterMuteAndPan() {
        var m = RoutingMatrix()
        m.setCell(RouteCell(input: 2, slot: 1, gainDB: -6.0206, pan: 0))
        m.setCell(RouteCell(input: 0, slot: 1, gainDB: 0, pan: -1))
        m.setMaster(MicMaster(slot: 1, gainDB: 6.0206))
        var p = ParamsBuilder.build(matrix: m, activeSlots: [1], inputCount: 6)
        #expect(abs(daf_params_get_gain(&p, 1, 0, 2) - 1) < 1e-4)
        #expect(abs(daf_params_get_gain(&p, 1, 1, 2) - 1) < 1e-4)
        #expect(abs(daf_params_get_gain(&p, 1, 0, 0) - 2) < 1e-3)
        #expect(daf_params_get_gain(&p, 1, 1, 0) == 0)
        #expect(p.used_mask == 0b101)
        #expect(p.slot_active.1 == 1 && p.slot_active.0 == 0)

        m.setMaster(MicMaster(slot: 1, gainDB: 0, muted: true))
        p = ParamsBuilder.build(matrix: m, activeSlots: [1], inputCount: 6)
        #expect(p.used_mask == 0)
    }

    @Test func offCellsInactiveSlotsAndOutOfRangeInputsAreIgnored() {
        var m = RoutingMatrix()
        m.setCell(RouteCell(input: 0, slot: 0, enabled: false))
        m.setCell(RouteCell(input: 1, slot: 0, gainDB: -80)) // clamps to -60 = off
        m.setCell(RouteCell(input: 9, slot: 0))              // beyond the device's inputs
        m.setCell(RouteCell(input: 2, slot: 3))              // slot not active
        let p = ParamsBuilder.build(matrix: m, activeSlots: [0], inputCount: 6)
        #expect(p.used_mask == 0)
    }

    @Test func defaultsAreAddedOnceAndClearingSticks() {
        var m = RoutingMatrix()
        let first = m.ensureDefaults(slots: [0, 1, 7], inputCount: 6)
        #expect(first)
        #expect(m.cell(input: 0, slot: 0) != nil)
        #expect(m.cell(input: 1, slot: 1) != nil)
        #expect(m.cell(input: 1, slot: 7) != nil) // 7 % 6
        m.removeCell(input: 0, slot: 0)
        let second = m.ensureDefaults(slots: [0, 1, 7], inputCount: 6)
        #expect(!second)
        #expect(m.cell(input: 0, slot: 0) == nil)
        m.clearSlot(0)
        let third = m.ensureDefaults(slots: [0], inputCount: 6)
        #expect(third) // a re-added mic gets defaults again
    }

    @Test func monitorMaskCoversOnlyActiveMonitoredSlots() {
        var m = RoutingMatrix()
        m.setCell(RouteCell(input: 0, slot: 0))
        m.setCell(RouteCell(input: 1, slot: 2))
        let p = ParamsBuilder.build(matrix: m, activeSlots: [0, 2], inputCount: 4,
                                    monitoredSlots: [2, 5], monitorGainDB: -6.0206)
        #expect(p.monitor_mask == 0b100)
        #expect(abs(p.monitor_gain - 0.5) < 1e-4)
    }

    @Test func configsFromOlderVersionsStillLoad() throws {
        let old = #"{"schema":1,"sourceUID":"dev","alwaysOn":true,"feederBufferFrames":128,"liveMetersWhenIdle":false,"routing":{"dev":{"cells":[{"input":1,"slot":0,"enabled":true,"gainDB":-3,"pan":0}],"masters":[],"initializedSlots":[0]}}}"#
        let c = try JSONDecoder().decode(AppConfig.self, from: Data(old.utf8))
        #expect(c.sourceUID == "dev" && c.alwaysOn && c.feederBufferFrames == 128)
        #expect(c.routing["dev"]?.cell(input: 1, slot: 0)?.gainDB == -3)
        #expect(c.monitoredSlots.isEmpty && c.monitorDeviceUID == nil && c.monitorGainDB == 0)
    }

    @Test func configRoundTripsThroughJSON() throws {
        var c = AppConfig()
        c.sourceUID = "dev"
        var m = RoutingMatrix()
        m.setCell(RouteCell(input: 3, slot: 2, gainDB: -3, pan: 0.25))
        m.setMaster(MicMaster(slot: 2, gainDB: 2, muted: true))
        c.routing["dev"] = m
        c.alwaysOn = true
        c.feederBufferFrames = 128
        c.monitoredSlots = [1, 3]
        c.monitorDeviceUID = "out"
        c.monitorChannelOffset = 2
        c.monitorGainDB = -4
        let decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(c))
        #expect(decoded == c)
    }

    @Test func driverConfigEncodingMatchesTheProtocol() {
        let dict = DriverClient.encode([MicSlotConfig(slot: 0, name: "Voice"), MicSlotConfig(slot: 3, name: "Synth")])
            as NSDictionary
        #expect((dict[DAF_KEY_SCHEMA] as? Int) == Int(DAF_CONFIG_SCHEMA))
        let mics = dict[DAF_KEY_MICS] as? [[String: Any]]
        #expect(mics?.count == 2)
        #expect(mics?[1][DAF_KEY_SLOT] as? Int == 3)
        #expect(mics?[1][DAF_KEY_NAME] as? String == "Synth")
        #expect(MicSlotConfig(slot: 3, name: "x").uid == "local.discordaudiofix.mic.3")
    }

    @Test func driverConfigValidationMirrorsTheDriver() {
        #expect(DriverClient.validate([MicSlotConfig(slot: 0, name: "A")]) == nil)
        #expect(DriverClient.validate([MicSlotConfig(slot: 0, name: "A"), MicSlotConfig(slot: 0, name: "B")]) != nil)
        #expect(DriverClient.validate([MicSlotConfig(slot: 1, name: "A"), MicSlotConfig(slot: 2, name: "A")]) != nil)
        #expect(DriverClient.validate([MicSlotConfig(slot: 8, name: "A")]) != nil)
        #expect(DriverClient.validate([MicSlotConfig(slot: 1, name: " ")]) != nil)
        #expect(DriverClient.validate([MicSlotConfig(slot: 1, name: String(repeating: "x", count: 64))]) != nil)
    }
}

@Suite("Mixer through the realtime core")
struct MixerTests {
    /// Runs the core at 1:1 with constant inputs and returns the last output frame.
    func render(_ params: daf_params, inputs: [Float], cycles: Int = 400) -> [Float] {
        var cfg = daf_core_config(in_channels: UInt32(inputs.count), in_rate: 48000, out_rate: 48000,
                                  max_out_frames: 4096, host_ticks_per_second: 24_000_000)
        let core = daf_core_create(&cfg)!
        defer { daf_core_destroy(core) }
        var p = params
        daf_core_publish(core, &p)
        let inBuf = InterleavedBuffer(channels: inputs.count, frames: 256)
        let outBuf = InterleavedBuffer(channels: 16, frames: 256)
        for f in 0..<256 { for c in inputs.indices { inBuf[f, c] = inputs[c] } }
        let tpf = 500.0
        for k in 0..<cycles {
            var inTs = timeStamp(sample: Double(k * 256), host: UInt64(1_000_000 + Double(k * 256) * tpf), rateScalar: 1)
            daf_core_capture(core, &inBuf.list, &inTs)
            let out = 1_000_000 + Double(k * 256) * tpf - 2000 * tpf
            var outTs = timeStamp(sample: Double(k * 256), host: UInt64(out), rateScalar: 1)
            var nowTs = timeStamp(sample: 0, host: UInt64(1_000_000 + Double((k + 1) * 256) * tpf + 100), rateScalar: 1)
            daf_core_render(core, &outBuf.list, &outTs, &nowTs)
        }
        return (0..<16).map { outBuf[255, $0] }
    }

    @Test func routesInputsToTheRightFeederChannels() {
        var m = RoutingMatrix()
        m.setCell(RouteCell(input: 1, slot: 2, gainDB: -6.0206, pan: 0)) // 0.5 to both
        m.setCell(RouteCell(input: 3, slot: 2, gainDB: 0, pan: 1))       // right only
        m.setCell(RouteCell(input: 0, slot: 0))
        let params = ParamsBuilder.build(matrix: m, activeSlots: [0, 2], inputCount: 4)
        let out = render(params, inputs: [0.1, 0.4, 0.05, 0.2])
        #expect(abs(out[0] - 0.1) < 1e-4 && abs(out[1] - 0.1) < 1e-4) // slot 0
        #expect(abs(out[4] - 0.2) < 1e-4)                            // slot 2 L: 0.5*0.4
        #expect(abs(out[5] - 0.4) < 1e-4)                            // slot 2 R: 0.5*0.4 + 0.2
        for k in [2, 3, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15] {
            #expect(out[k] == 0, "channel \(k)")
        }
    }

    @Test func outputIsClampedToFullScale() {
        var m = RoutingMatrix()
        m.setCell(RouteCell(input: 0, slot: 0, gainDB: 24))
        let out = render(ParamsBuilder.build(matrix: m, activeSlots: [0], inputCount: 1), inputs: [0.9])
        #expect(out[0] == 1 && out[1] == 1)
    }
}
