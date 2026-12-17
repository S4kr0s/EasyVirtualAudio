import CoreAudio
import DAFCore
import DAFEngine
import DAFShared
import Foundation
import Testing

@Suite("Hardening, safety & I/O debouncing")
struct HardeningAndPerfTests {
    // MARK: - VRing masked write & boundary safety

    @Test func vringMaskedWriteSkipsInactiveSlotsWithoutStaleAudio() throws {
        let ring = try #require(daf_vring_create())
        defer { daf_vring_destroy(ring) }
        let frames = 256
        let ch = Int(DAF_FEEDER_CHANNELS)
        let lap0 = [Float](repeating: 0.75, count: frames * ch)
        daf_vring_write(ring, 0, lap0, UInt32(frames))

        // One full ring lap later, write only slots 0 and 2 via slot_mask.
        let t1 = Int64(DAF_VRING_FRAMES)
        var lap1 = [Float](repeating: 0, count: frames * ch)
        for f in 0..<frames {
            lap1[f * ch + 0] = 0.25
            lap1[f * ch + 1] = -0.25
            lap1[f * ch + 4] = 0.5
            lap1[f * ch + 5] = -0.5
        }
        daf_vring_write_masked(ring, t1, lap1, UInt32(frames), 0b0000_0101)

        var out = [Float](repeating: -9, count: frames * 2)
        for slot in 0..<Int(DAF_MAX_SLOTS) {
            daf_vring_read(ring, UInt32(slot), t1, &out, UInt32(frames))
            switch slot {
            case 0:
                #expect(out[0] == 0.25 && out[1] == -0.25 && out[(frames - 1) * 2] == 0.25)
            case 2:
                #expect(out[0] == 0.5 && out[1] == -0.5 && out[(frames - 1) * 2] == 0.5)
            default:
                #expect(out.allSatisfy { $0 == 0 }, "slot \(slot) leaked stale audio from previous lap")
            }
        }
        var stats = daf_vring_stats()
        daf_vring_get_stats(ring, &stats)
        #expect(stats.gap_frames.1 == 0 && stats.gap_frames.3 == 0 && stats.gap_frames.7 == 0)
    }

    @Test func vringHandlesNullOversizedAndInvalidSlotsSafely() throws {
        let ring = try #require(daf_vring_create())
        defer { daf_vring_destroy(ring) }

        daf_vring_write(nil, 0, nil, 64)
        daf_vring_write_masked(ring, 0, nil, 64, 0) // silent masked write with nil data is valid
        daf_vring_write_masked(ring, 0, nil, 64, 1) // non-zero mask with nil data is safely ignored
        daf_vring_set_feeder_running(nil, 1)
        var stats = daf_vring_stats()
        daf_vring_get_stats(nil, &stats)

        var out = [Float](repeating: 1, count: 64 * 2)
        daf_vring_read(ring, 99, 0, &out, 64) // out-of-range slot -> silence
        #expect(out.allSatisfy { $0 == 0 })

        // Oversized write (> DAF_VRING_FRAMES) keeps the newest DAF_VRING_FRAMES cleanly.
        let over = Int(DAF_VRING_FRAMES) + 128
        let ch = Int(DAF_FEEDER_CHANNELS)
        var big = [Float](repeating: 0, count: over * ch)
        for f in 0..<over { big[f * ch] = Float(f) }
        daf_vring_write(ring, 0, big, UInt32(over))
        daf_vring_read(ring, 0, Int64(over - 64), &out, 64)
        #expect(out[0] == Float(over - 64) && out[63 * 2] == Float(over - 1))
    }

    @Test func vringConcurrentMaskedStressNeverTears() throws {
        let ring = try #require(daf_vring_create())
        defer { daf_vring_destroy(ring) }
        let shared = UnsafeSendable(value: ring)
        let done = ManagedAtomicFlag()
        let block = 256

        let writer = Thread {
            var t: Int64 = 0
            var buf = [Float](repeating: 0, count: block * 16)
            var mask: UInt8 = 0b0000_0011
            while t < 400_000 {
                for f in 0..<block {
                    let v = Float((t + Int64(f)) % 50_000) * 1e-4 + 1.0
                    buf[f * 16 + 0] = v
                    buf[f * 16 + 1] = -v
                    buf[f * 16 + 2] = v * 2
                    buf[f * 16 + 3] = -v * 2
                }
                daf_vring_write_masked(shared.value, t, buf, UInt32(block), mask)
                mask = mask == 0b0000_0011 ? 0b0000_0001 : 0b0000_0011
                t += Int64(block)
            }
            done.set()
        }
        writer.start()

        var bad = 0
        var out = [Float](repeating: 0, count: 128 * 2)
        while !done.isSet {
            var st = daf_vring_stats()
            daf_vring_get_stats(ring, &st)
            guard st.frames_written > 1024 else { continue }
            let t = Int64(st.frames_written) - 1024
            daf_vring_read(ring, 1, t, &out, 128)
            for f in 0..<128 {
                let l = out[f * 2], r = out[f * 2 + 1]
                if l == 0 && r == 0 { continue }
                let expected = (Float((t + Int64(f)) % 50_000) * 1e-4 + 1.0) * 2
                if l != expected || r != -expected { bad += 1 }
            }
        }
        #expect(bad == 0)
    }

    // MARK: - SHM validation

    @Test func shmValidationRejectsCorruptHeaders() {
        let name = "/daf.t.\(getpid()).\(UInt32.random(in: 1...999_999))"
        setenv("DAF_SHM_NAME", name, 1)
        defer {
            shm_unlink(name)
            unsetenv("DAF_SHM_NAME")
        }

        var clock = daf_clock()
        daf_clock_init(&clock, 1000, 125, 3, 48000, UInt32(DAF_ZERO_TIMESTAMP_PERIOD))
        var writer = daf_shm_mapping()
        #expect(daf_shm_create(&clock, UInt32(DAF_SAMPLE_RATE), 42, &writer) == 0)
        defer { daf_shm_unmap(&writer) }

        var reader = daf_shm_mapping()
        #expect(daf_shm_open(&reader) == 0)
        #expect(daf_shm_header_of(&reader)?.pointee.generation == 42)
        daf_shm_unmap(&reader)

        // Corrupt header fields one by one and confirm daf_shm_open rejects each with EINVAL.
        let hdr = writer.base.assumingMemoryBound(to: daf_shm_header.self)
        let saved = hdr.pointee

        hdr.pointee.layout = 999
        #expect(daf_shm_open(&reader) == EINVAL)
        hdr.pointee = saved

        hdr.pointee.ticks_per_frame = .nan
        #expect(daf_shm_open(&reader) == EINVAL)
        hdr.pointee = saved

        hdr.pointee.sample_rate = 44100
        #expect(daf_shm_open(&reader) == EINVAL)
        hdr.pointee = saved

        hdr.pointee.magic = 0
        #expect(daf_shm_open(&reader) == EINVAL)
        hdr.pointee = saved

        #expect(daf_shm_open(&reader) == 0)
        daf_shm_unmap(&reader)
    }

    // MARK: - Resampler & rate controller safety + table cache

    @Test func resamplerSafetyCachingAndFusedEvalAccuracy() {
        var bad = daf_resampler()
        for ratio in [0.0, -1.0, .nan, .infinity, -.infinity] {
            #expect(daf_resampler_init(&bad, ratio) != 0)
        }

        var rs1 = daf_resampler()
        var rs2 = daf_resampler()
        #expect(daf_resampler_init(&rs1, 1.0) == 0)
        #expect(daf_resampler_init(&rs2, 1.0) == 0)
        #expect(rs1.table == rs2.table, "identical resampler ratios should share the cached table")
        daf_resampler_free(&rs1)
        defer { daf_resampler_free(&rs2) }

        let taps = Int(rs2.taps)
        var kernel = [Float](repeating: 0, count: taps)
        let signal = (0..<(taps + 8)).map { Float(sin(Double($0) * 0.17)) }

        // Extreme / NaN fractional phases must never crash or produce NaN.
        for mu in [-100.0, -0.0001, 0.0, 0.37, 0.999999, 1.0, 1.5, .nan, .infinity, -.infinity] {
            daf_resampler_kernel(&rs2, mu, &kernel)
            #expect(kernel.allSatisfy { $0.isFinite }, "non-finite kernel for mu=\(mu)")
            let fused = signal.withUnsafeBufferPointer { daf_resampler_eval(&rs2, mu, $0.baseAddress!) }
            let separate = signal.withUnsafeBufferPointer { daf_dot(kernel, $0.baseAddress!, UInt32(taps)) }
            #expect(fused.isFinite)
            #expect(abs(fused - separate) < 1e-5, "fused \(fused) vs separate \(separate) at mu=\(mu)")
        }
    }

    @Test func rateControllerSurvivesNaNAndZeroDt() {
        var rc = daf_rate_ctrl()
        daf_rate_ctrl_defaults(&rc)
        daf_rate_ctrl_reset(&rc, .nan, -1, .infinity)
        for (lat, dt) in [(Double.nan, 0.01), (100.0, 0.0), (100.0, -0.01), (.infinity, 0.01)] {
            let r = daf_rate_ctrl_update(&rc, lat, .nan, -1, 1.0, dt)
            #expect(r.isFinite && r > 0)
        }
    }

    // MARK: - Core engine crash resilience

    @Test func coreSanitizesNaNInputsAndCapsPushJumps() throws {
        var badCfg = daf_core_config(in_channels: 0, in_rate: 48000, out_rate: 48000,
                                     max_out_frames: 256, host_ticks_per_second: 24_000_000)
        #expect(daf_core_create(&badCfg) == nil)
        badCfg.in_channels = 99
        #expect(daf_core_create(&badCfg) == nil)

        var cfg = daf_core_config(in_channels: 2, in_rate: 48000, out_rate: 48000,
                                  max_out_frames: 256, host_ticks_per_second: 24_000_000)
        let core = try #require(daf_core_create(&cfg))
        defer { daf_core_destroy(core) }
        let ring = try #require(daf_vring_create())
        defer { daf_vring_destroy(ring) }

        var params = daf_params()
        daf_params_clear(&params, 2)
        daf_params_set_slot_active(&params, 0, 1)
        daf_params_set_gain(&params, 0, 0, 0, 1)
        daf_core_publish(core, &params)

        let inBuf = InterleavedBuffer(channels: 2, frames: 256)
        for f in 0..<256 { inBuf[f, 0] = f % 2 == 0 ? .nan : 5.0 }
        var ts = timeStamp(sample: .nan, host: 1_000_000, rateScalar: .infinity)
        daf_core_capture(core, &inBuf.list, &ts)

        // Invalid push arguments and huge host-time jumps must not crash or hang.
        daf_core_push(core, ring, 500, 1_000_000, 500) // now < anchor
        daf_core_push(core, ring, 2_000_000, 1_000_000, .nan)
        daf_core_push(core, ring, 1_000_000 + 24_000_000 * 3600, 1_000_000, 500) // 1 hour jump

        let outBuf = InterleavedBuffer(channels: 16, frames: 256)
        var outTs = timeStamp(sample: 0, host: 1_000_000, rateScalar: 1)
        var nowTs = timeStamp(sample: 0, host: 1_100_000, rateScalar: 1)
        daf_core_render(core, &outBuf.list, &outTs, &nowTs)
        for f in 0..<256 {
            #expect(outBuf[f, 0].isFinite && abs(outBuf[f, 0]) <= 1)
        }
    }

    // MARK: - File I/O dirty-check, debouncing & teardown

    @Test func configStoreDirtyCheckSkipsRedundantWrites() throws {
        let suite = "de.sakros.EasyVirtualAudio.tests.store.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfigStore(defaults: defaults)
        var cfg = AppConfig()
        cfg.sourceUID = "usb-interface"
        #expect(store.save(cfg))
        #expect(store.writeCount == 1)

        // 50 identical saves produce 0 additional disk writes.
        for _ in 0..<50 {
            #expect(!store.save(cfg))
        }
        #expect(store.writeCount == 1)

        cfg.monitorGainDB = -6
        #expect(store.save(cfg))
        #expect(store.writeCount == 2)

        // Reloading primes the dirty-check baseline so saving unchanged skips writing.
        let reloaded = ConfigStore(defaults: defaults)
        let loaded = reloaded.load()
        #expect(loaded == cfg)
        #expect(!reloaded.save(loaded))
        #expect(reloaded.writeCount == 0)
    }

    @Test func coordinatorDebouncesSliderStormsAndFlushesOnDeinit() async throws {
        let suite = "de.sakros.EasyVirtualAudio.tests.debounce.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfigStore(defaults: defaults)
        weak var weakCoord: CaptureCoordinator?
        do {
            let coordinator = CaptureCoordinator(store: store, saveDebounce: 10.0)
            weakCoord = coordinator
            coordinator.setSource(uid: "dev-1")
            for step in 0..<100 {
                var matrix = RoutingMatrix()
                matrix.setCell(RouteCell(input: 0, slot: 0, gainDB: -30.0 + Double(step) * 0.3, pan: Double(step) / 100.0 - 0.5))
                coordinator.updateRouting(matrix)
                coordinator.setMonitorGain(dB: -20.0 + Double(step) * 0.2)
            }
            // Before flush or debounce expiry, 200+ rapid slider mutations have written 0 times.
            #expect(store.writeCount == 0)
            coordinator.flush()
            #expect(store.writeCount == 1, "200 slider ticks must coalesce into 1 write, got \(store.writeCount)")

            // Mutate once more and release before the 10s debounce timer fires; deinit must flush.
            coordinator.setMonitorGain(dB: -3.5)
        }
        // Wait briefly for the queued async edit + deinit to finish (also verifies no retain cycle).
        for _ in 0..<50 where weakCoord != nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(weakCoord == nil, "CaptureCoordinator must not retain itself via pending debounce work item")
        #expect(store.writeCount == 2, "deinit must flush dirty config without losing the last edit")
        let finalConfig = ConfigStore(defaults: defaults).load()
        #expect(finalConfig.sourceUID == "dev-1")
        #expect(abs(finalConfig.monitorGainDB - (-3.5)) < 1e-9)
        #expect(finalConfig.routing["dev-1"]?.cell(input: 0, slot: 0) != nil)

        // Also verify automatic debounced write fires once after a short debounce window.
        let store2 = ConfigStore(defaults: defaults, key: "config.debounce.auto")
        let autoCoord = CaptureCoordinator(store: store2, saveDebounce: 0.08)
        for i in 0..<30 { autoCoord.setMonitorGain(dB: -Double(i)) }
        try? await Task.sleep(for: .milliseconds(250))
        #expect(store2.writeCount == 1, "30 rapid edits should auto-coalesce into 1 debounced write")
    }

    @Test func engineIdleZeroAllocMeterReadAndIdempotentStop() {
        let engine = Engine()
        var inPeaks = [Float](repeating: 1, count: 4)
        var micPeaks = [Float](repeating: 1, count: 16)
        engine.readMeters(inputs: &inPeaks, mics: &micPeaks)
        #expect(inPeaks.allSatisfy { $0 == 0 } && micPeaks.allSatisfy { $0 == 0 })

        var empty: [Float] = []
        engine.readMeters(inputs: &empty, mics: &micPeaks)
        #expect(!engine.isRunning && !engine.isMonitoring)
        engine.stop()
        engine.stop()
    }
}
