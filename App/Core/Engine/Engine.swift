import CoreAudio
import DAFEngine
import Foundation

public final class Engine: @unchecked Sendable {
    private let raw: OpaquePointer?, ringLock = NSLock()
    private var retainedRing: SharedRing?

    public init() { raw = daf_engine_create() }
    deinit { if let raw { daf_engine_destroy(raw) }; ringLock.withLock { retainedRing = nil } }

    private func requireRaw(_ op: String) throws -> OpaquePointer {
        guard let raw else { throw HALError(kAudioHardwareUnspecifiedError, op) }
        return raw
    }

    public func start(source: AudioObjectID, feeder: AudioObjectID, feederBufferFrames: Int) throws {
        let st = daf_engine_start(try requireRaw("engine start"), source, feeder, UInt32(max(0, feederBufferFrames)))
        ringLock.withLock { retainedRing = nil }
        guard st == noErr else { throw HALError(st, "engine start") }
    }

    public func startPush(source: AudioObjectID, ring: SharedRing) throws {
        let raw = try requireRaw("engine start"), prev = ringLock.withLock { retainedRing }; defer { _ = prev }
        let st = daf_engine_start_push(raw, source, ring.vring, ring.anchorHost, ring.ticksPerFrame)
        guard st == noErr else { ringLock.withLock { retainedRing = nil }; throw HALError(st, "engine start") }
        ringLock.withLock { retainedRing = ring }
    }

    public func setMonitor(device: AudioObjectID?, channel: Int) throws {
        let st = daf_engine_set_monitor(try requireRaw("monitor start"), device ?? 0, UInt32(max(0, channel)))
        guard st == noErr else { throw HALError(st, "monitor start") }
    }

    public var isMonitoring: Bool { raw.map { daf_engine_monitor_active($0) != 0 } ?? false }
    public var isRunning: Bool { raw.map { daf_engine_is_running($0) != 0 } ?? false }
    public func stop() { if let raw { daf_engine_stop(raw) }; ringLock.withLock { retainedRing = nil } }
    public func publish(_ params: daf_params) { if let raw { var p = params; daf_engine_publish(raw, &p) } }
    public func setTestTone(channel: Int?, hz: Double = 997, amplitude: Float = 0.5) { if let raw { daf_engine_set_test_tone(raw, Int32(channel ?? -1), hz, amplitude) } }
    public func stats() -> daf_engine_stats { var s = daf_engine_stats(); if let raw { daf_engine_get_stats(raw, &s) }; return s }
    public func monitorStats() -> daf_engine_stats { var s = daf_engine_stats(); if let raw { daf_engine_get_monitor_stats(raw, &s) }; return s }

    public func readMeters(inputs: inout [Float], mics: inout [Float]) {
        if mics.count < Int(DAF_OUT_CHANNELS) { mics = [Float](repeating: 0, count: Int(DAF_OUT_CHANNELS)) }
        guard let raw else {
            for i in inputs.indices { inputs[i] = 0 }; for i in mics.indices { mics[i] = 0 }; return
        }
        let n = UInt32(inputs.count)
        if n > 0 { daf_engine_read_meters(raw, &inputs, n, &mics) } else { daf_engine_read_meters(raw, nil, 0, &mics) }
    }
}

public enum ParamsBuilder {
    public static func linear(dB: Double) -> Float { dB <= RoutingMatrix.minGainDB ? 0 : Float(pow(10, dB / 20)) }
    public static func panGains(_ pan: Double) -> (left: Float, right: Float) {
        let p = Float(min(max(pan, -1), 1)); return (p <= 0 ? 1 : 1 - p, p >= 0 ? 1 : 1 + p)
    }

    public static func build(matrix: RoutingMatrix, activeSlots: Set<Int>, inputCount: Int,
                             monitoredSlots: Set<Int> = [], monitorGainDB: Double = 0) -> daf_params {
        var p = daf_params(); daf_params_clear(&p, UInt32(min(inputCount, Int(DAF_MAX_INPUTS))))
        for s in activeSlots where (0..<Int(DAF_SLOTS)).contains(s) { daf_params_set_slot_active(&p, UInt32(s), 1) }
        for c in matrix.cells where c.enabled && activeSlots.contains(c.slot) && (0..<min(inputCount, Int(DAF_MAX_INPUTS))).contains(c.input) {
            let m = matrix.master(slot: c.slot); if m.muted { continue }
            let g = linear(dB: c.gainDB) * linear(dB: m.gainDB); if g == 0 { continue }
            let (l, r) = panGains(c.pan), sl = UInt32(c.slot), inp = UInt32(c.input)
            daf_params_set_gain(&p, sl, 0, inp, daf_params_get_gain(&p, sl, 0, inp) + g * l)
            daf_params_set_gain(&p, sl, 1, inp, daf_params_get_gain(&p, sl, 1, inp) + g * r)
        }
        let mask = monitoredSlots.intersection(activeSlots).filter { (0..<Int(DAF_SLOTS)).contains($0) }.reduce(UInt8(0)) { $0 | (1 << UInt8($1)) }
        daf_params_set_monitor(&p, mask, linear(dB: monitorGainDB))
        return p
    }
}
