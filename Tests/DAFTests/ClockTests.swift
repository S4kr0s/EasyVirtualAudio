import DAFShared
import Testing

@Suite("Shared plug-in clock")
struct ClockTests {
    @Test func appleSiliconTimebaseGives500TicksPerFrame() {
        var clock = daf_clock()
        daf_clock_init(&clock, 1000, 125, 3, 48000, UInt32(DAF_ZERO_TIMESTAMP_PERIOD))
        #expect(clock.ticks_per_frame == 500)
    }

    @Test func zeroTimestampsAreMonotonicAndNotInTheFuture() {
        var clock = daf_clock()
        daf_clock_init(&clock, 5_000_000, 125, 3, 48000, UInt32(DAF_ZERO_TIMESTAMP_PERIOD))
        var lastSample = -1.0
        var now: UInt64 = 5_000_000
        for _ in 0..<10_000 {
            var st = 0.0
            var ht: UInt64 = 0
            daf_clock_zero_timestamp(&clock, now, &st, &ht)
            #expect(ht <= now)
            #expect(st >= lastSample)
            #expect(st.truncatingRemainder(dividingBy: Double(DAF_ZERO_TIMESTAMP_PERIOD)) == 0)
            // Host time and sample time stay consistent: 500 ticks per frame.
            #expect(Double(ht - clock.anchor_host) == st * 500)
            lastSample = st
            now += 777_777
        }
    }

    @Test func nonIntegerTicksPerFrameStaysConsistent() {
        var clock = daf_clock()
        daf_clock_init(&clock, 0, 125, 3, 44100, UInt32(DAF_ZERO_TIMESTAMP_PERIOD))
        var st = 0.0
        var ht: UInt64 = 0
        let now: UInt64 = 24_000_000 * 3600 * 24 * 30 // a month of uptime
        daf_clock_zero_timestamp(&clock, now, &st, &ht)
        let expectedHost = st * clock.ticks_per_frame
        #expect(abs(Double(ht) - expectedHost) < 2)
        #expect(ht <= now)
    }
}
