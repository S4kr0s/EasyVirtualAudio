import CoreAudio
import DAFEngine
import Foundation

/// Swift owner of the C engine. The C side serializes control calls internally, and meter/stat
/// reads never block, so this type may be used from any thread.
public final class Engine: @unchecked Sendable {
    private let raw: OpaquePointer

    public init() {
        raw = daf_engine_create()
    }

    deinit {
        daf_engine_destroy(raw)
    }

    public func start(source: AudioObjectID, feeder: AudioObjectID, feederBufferFrames: Int) throws {
        let status = daf_engine_start(raw, source, feeder, UInt32(feederBufferFrames))
        guard status == noErr else { throw HALError(status, "engine start") }
    }

    /// Shared-memory mode: no audio output from this process.
    public func startPush(source: AudioObjectID, ring: SharedRing) throws {
        let status = daf_engine_start_push(raw, source, ring.vring, ring.anchorHost, ring.ticksPerFrame)
        guard status == noErr else { throw HALError(status, "engine start") }
    }

    /// Live monitor of the monitored slots on `device` (nil = off), channels channel/channel+1.
    public func setMonitor(device: AudioObjectID?, channel: Int) throws {
        let status = daf_engine_set_monitor(raw, device ?? 0, UInt32(max(0, channel)))
        guard status == noErr else { throw HALError(status, "monitor start") }
    }

    public var isMonitoring: Bool { daf_engine_monitor_active(raw) != 0 }

    public func monitorStats() -> daf_engine_stats {
        var s = daf_engine_stats()
        daf_engine_get_monitor_stats(raw, &s)
        return s
    }

    public func stop() {
        daf_engine_stop(raw)
    }

    public var isRunning: Bool { daf_engine_is_running(raw) != 0 }

    public func publish(_ params: daf_params) {
        var p = params
        daf_engine_publish(raw, &p)
    }

    /// `channel` nil turns the tone off.
    public func setTestTone(channel: Int?, hz: Double = 997, amplitude: Float = 0.5) {
        daf_engine_set_test_tone(raw, Int32(channel ?? -1), hz, amplitude)
    }

    /// Peaks since the previous read: per source input, and per feeder channel (slot*2 + L/R).
    public func readMeters(inputs: Int) -> (inputs: [Float], mics: [Float]) {
        var input = [Float](repeating: 0, count: max(inputs, 1))
        var mics = [Float](repeating: 0, count: Int(DAF_OUT_CHANNELS))
        daf_engine_read_meters(raw, &input, UInt32(inputs), &mics)
        return (Array(input.prefix(inputs)), mics)
    }

    public func stats() -> daf_engine_stats {
        var s = daf_engine_stats()
        daf_engine_get_stats(raw, &s)
        return s
    }
}
