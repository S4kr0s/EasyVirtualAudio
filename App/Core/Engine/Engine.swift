import CoreAudio
import DAFEngine
import Foundation

/// Swift owner of the C engine. The C side serializes control calls internally, and meter/stat
/// reads never block, so this type may be used from any thread. Retains the active `SharedRing`
/// until the capture IOProc has completely stopped, preventing unmap-while-running crashes.
public final class Engine: @unchecked Sendable {
    private let raw: OpaquePointer?
    private let ringLock = NSLock()
    private var retainedRing: SharedRing?

    public init() {
        raw = daf_engine_create()
    }

    deinit {
        if let raw { daf_engine_destroy(raw) }
        ringLock.withLock { retainedRing = nil }
    }

    private func requireRaw(_ op: String) throws -> OpaquePointer {
        guard let raw else { throw HALError(kAudioHardwareUnspecifiedError, op) }
        return raw
    }

    public func start(source: AudioObjectID, feeder: AudioObjectID, feederBufferFrames: Int) throws {
        let raw = try requireRaw("engine start")
        let status = daf_engine_start(raw, source, feeder, UInt32(max(0, feederBufferFrames)))
        ringLock.withLock { retainedRing = nil }
        guard status == noErr else { throw HALError(status, "engine start") }
    }

    /// Shared-memory mode: no audio output from this process.
    public func startPush(source: AudioObjectID, ring: SharedRing) throws {
        let raw = try requireRaw("engine start")
        // Retain the new ring while keeping the old ring alive until daf_engine_start_push stops it.
        let previous = ringLock.withLock { retainedRing }
        defer { _ = previous }
        let status = daf_engine_start_push(raw, source, ring.vring, ring.anchorHost, ring.ticksPerFrame)
        guard status == noErr else {
            ringLock.withLock { retainedRing = nil }
            throw HALError(status, "engine start")
        }
        ringLock.withLock { retainedRing = ring }
    }

    /// Live monitor of the monitored slots on `device` (nil = off), channels channel/channel+1.
    public func setMonitor(device: AudioObjectID?, channel: Int) throws {
        let raw = try requireRaw("monitor start")
        let status = daf_engine_set_monitor(raw, device ?? 0, UInt32(max(0, channel)))
        guard status == noErr else { throw HALError(status, "monitor start") }
    }

    public var isMonitoring: Bool { raw.map { daf_engine_monitor_active($0) != 0 } ?? false }

    public func monitorStats() -> daf_engine_stats {
        var s = daf_engine_stats()
        if let raw { daf_engine_get_monitor_stats(raw, &s) }
        return s
    }

    public func stop() {
        if let raw { daf_engine_stop(raw) }
        ringLock.withLock { retainedRing = nil }
    }

    public var isRunning: Bool { raw.map { daf_engine_is_running($0) != 0 } ?? false }

    public func publish(_ params: daf_params) {
        guard let raw else { return }
        var p = params
        daf_engine_publish(raw, &p)
    }

    /// `channel` nil turns the tone off.
    public func setTestTone(channel: Int?, hz: Double = 997, amplitude: Float = 0.5) {
        guard let raw else { return }
        daf_engine_set_test_tone(raw, Int32(channel ?? -1), hz, amplitude)
    }

    /// Zero-allocation meter read into caller-owned buffers.
    public func readMeters(inputs: inout [Float], mics: inout [Float]) {
        if mics.count < Int(DAF_OUT_CHANNELS) {
            mics = [Float](repeating: 0, count: Int(DAF_OUT_CHANNELS))
        }
        guard let raw else {
            for i in inputs.indices { inputs[i] = 0 }
            for i in mics.indices { mics[i] = 0 }
            return
        }
        let n = UInt32(inputs.count)
        if n > 0 {
            daf_engine_read_meters(raw, &inputs, n, &mics)
        } else {
            daf_engine_read_meters(raw, nil, 0, &mics)
        }
    }

    /// Peaks since the previous read: per source input, and per feeder channel (slot*2 + L/R).
    public func readMeters(inputs: Int) -> (inputs: [Float], mics: [Float]) {
        var input = [Float](repeating: 0, count: max(inputs, 0))
        var mics = [Float](repeating: 0, count: Int(DAF_OUT_CHANNELS))
        readMeters(inputs: &input, mics: &mics)
        return (input, mics)
    }

    public func stats() -> daf_engine_stats {
        var s = daf_engine_stats()
        if let raw { daf_engine_get_stats(raw, &s) }
        return s
    }
}
