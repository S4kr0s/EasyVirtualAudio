import DAFEngine
import Testing

@Suite("Legacy WebRTC capture ring (Discord) reproduction")
struct DiscordEmuTests {
    /// Drives the emulator like Discord: device blocks of 512 frames in, 10 ms (480) reads out.
    func misalignments(channels: Int, seconds: Double) -> (events: UInt64, perSecond: Double) {
        let emu = UnsafeMutablePointer<daf_discord_emu>.allocate(capacity: 1)
        defer { emu.deallocate() }
        daf_discord_emu_init(emu, UInt32(channels))
        let block = [Float](repeating: 0.5, count: 512 * channels)
        var out = [Float](repeating: 0, count: 480 * channels)
        let totalFrames = Int(seconds * 48000)
        var written = 0
        var read = 0
        while written < totalFrames {
            daf_discord_emu_write(emu, block, 512)
            written += 512
            while written - read >= 480 + 512 {
                read += Int(daf_discord_emu_read(emu, &out, 480))
            }
        }
        let events = emu.pointee.misalign_events
        return (events, Double(events) / seconds)
    }

    @Test func sixChannelDeviceMisalignsAbout4TimesPerSecond() {
        let r = misalignments(channels: 6, seconds: 30)
        // 65536 % 6 == 4: alignment shifts at every ring wrap, every ~228 ms at 48 kHz.
        #expect(r.perSecond > 4.0 && r.perSecond < 4.8, "got \(r.perSecond)/s")
    }

    @Test func powerOfTwoChannelCountsNeverMisalign() {
        for channels in [1, 2, 4, 8] {
            #expect(misalignments(channels: channels, seconds: 30).events == 0, "\(channels) ch")
        }
    }

    @Test func otherNonPowerOfTwoCountsAlsoMisalign() {
        for channels in [3, 10, 18] {
            #expect(misalignments(channels: channels, seconds: 30).events > 0, "\(channels) ch")
        }
    }
}
