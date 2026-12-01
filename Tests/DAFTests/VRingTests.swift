import DAFShared
import Foundation
import Testing

@Suite("Driver loopback ring")
struct VRingTests {
    let feederChannels = Int(DAF_FEEDER_CHANNELS)

    func pattern(_ t: Int64, _ ch: Int) -> Float {
        Float(ch) + Float(t % 100_000) * 1e-5
    }

    func writeBlock(_ ring: OpaquePointer, at t: Int64, frames: Int) {
        var block = [Float](repeating: 0, count: frames * feederChannels)
        for f in 0..<frames {
            for c in 0..<feederChannels {
                block[f * feederChannels + c] = pattern(t + Int64(f), c)
            }
        }
        daf_vring_write(ring, t, block, UInt32(frames))
    }

    @Test func roundTripPerSlot() throws {
        let ring = try #require(daf_vring_create())
        defer { daf_vring_destroy(ring) }
        let t0: Int64 = 1_234_567
        writeBlock(ring, at: t0, frames: 512)
        for slot in 0..<Int(DAF_MAX_SLOTS) {
            var out = [Float](repeating: -1, count: 512 * 2)
            daf_vring_read(ring, UInt32(slot), t0, &out, 512)
            for f in 0..<512 {
                #expect(out[f * 2] == pattern(t0 + Int64(f), 2 * slot))
                #expect(out[f * 2 + 1] == pattern(t0 + Int64(f), 2 * slot + 1))
            }
        }
    }

    @Test func unwrittenAndLappedFramesAreSilent() throws {
        let ring = try #require(daf_vring_create())
        defer { daf_vring_destroy(ring) }
        var out = [Float](repeating: -1, count: 256 * 2)
        daf_vring_read(ring, 0, 0, &out, 256)
        #expect(out.allSatisfy { $0 == 0 })

        writeBlock(ring, at: 0, frames: 256)
        // Same ring index one lap later: stamp mismatch -> silence, not stale audio.
        daf_vring_read(ring, 0, Int64(DAF_VRING_FRAMES), &out, 256)
        #expect(out.allSatisfy { $0 == 0 })

        var stats = daf_vring_stats()
        daf_vring_get_stats(ring, &stats)
        #expect(stats.gap_frames.0 == 512)
        #expect(stats.read_frames.0 == 512)
        #expect(stats.frames_written == 256)
    }

    @Test func gapsWhileFeedingAreCountedSeparately() throws {
        let ring = try #require(daf_vring_create())
        defer { daf_vring_destroy(ring) }
        daf_vring_set_feeder_running(ring, 1)
        var out = [Float](repeating: 0, count: 128 * 2)
        daf_vring_read(ring, 3, 1000, &out, 128)
        var stats = daf_vring_stats()
        daf_vring_get_stats(ring, &stats)
        #expect(stats.gap_frames_while_feeding.3 == 128)
        #expect(stats.feeder_running == 1)
    }

    @Test func concurrentWriterAndReaderNeverTear() throws {
        let ring = try #require(daf_vring_create())
        defer { daf_vring_destroy(ring) }
        let shared = UnsafeSendable(value: ring)
        let totalFrames: Int64 = 2_000_000
        let block = 480
        let done = ManagedAtomicFlag()

        let writer = Thread {
            var t: Int64 = 0
            var buf = [Float](repeating: 0, count: block * 16)
            while t < totalFrames {
                for f in 0..<block {
                    for c in 0..<16 {
                        buf[f * 16 + c] = Float(c) + Float((t + Int64(f)) % 100_000) * 1e-5
                    }
                }
                daf_vring_write(shared.value, t, buf, UInt32(block))
                t += Int64(block)
            }
            done.set()
        }
        writer.start()

        var bad = 0
        var checked = 0
        var out = [Float](repeating: 0, count: 256 * 2)
        while !done.isSet {
            var stats = daf_vring_stats()
            daf_vring_get_stats(ring, &stats)
            let written = Int64(stats.frames_written)
            guard written > 1024 else { continue }
            let t = written - 1024 // stay behind the writer, like a real mic reader
            daf_vring_read(ring, 1, t, &out, 256)
            for f in 0..<256 {
                let l = out[f * 2], r = out[f * 2 + 1]
                if l == 0 && r == 0 { continue } // gap: allowed, never torn
                let expectedL = Float(2) + Float((t + Int64(f)) % 100_000) * 1e-5
                let expectedR = Float(3) + Float((t + Int64(f)) % 100_000) * 1e-5
                if l != expectedL || r != expectedR { bad += 1 }
                checked += 1
            }
        }
        #expect(bad == 0)
        #expect(checked > 0)
    }
}

/// Minimal cross-thread flag for the stress test.
final class ManagedAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
