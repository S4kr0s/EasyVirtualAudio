// eva-probe — diagnostics for EasyVirtualAudio on real hardware.
//
//   eva-probe list                          devices (our hidden feeder included)
//   eva-probe info <device>                 formats, latency, buffer sizes of a device
//   eva-probe config [SLOT=NAME ...]        show / replace the driver's virtual mics
//   eva-probe status                        driver runtime status (clients, gap counters)
//   eva-probe procs                         processes doing audio IO (what screen capture can hear)
//   eva-probe loopback [--seconds N]        tones into the feeder, verified on every mic
//   eva-probe discord-emu <device> [--seconds N]
//                                           replays Discord's capture ring on a live device
//   eva-probe timing <device> [--seconds N] IO timestamp quality (rate scalar, continuity)
//   eva-probe tone-check <device> [--channel C] [--hz F] [--seconds N] [--report S]
//                                           continuity/drift check of a test tone
//
// <device> is a UID, a name fragment, "mic:N" (virtual mic slot N) or "feeder".
// Reading a device needs microphone permission for the terminal app.
import CoreAudio
import DAFCore
import DAFEngine
import DAFProbe
import DAFShared
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

struct ProbeError: Error, CustomStringConvertible {
    let description: String
}

nonisolated(unsafe) var arguments = Array(CommandLine.arguments.dropFirst()) // single-threaded CLI

func option(_ name: String, default value: Double) -> Double {
    if let i = arguments.firstIndex(of: name), i + 1 < arguments.count, let v = Double(arguments[i + 1]) {
        arguments.removeSubrange(i...(i + 1))
        return v
    }
    return value
}

func resolveDevice(_ spec: String) throws -> AudioObjectID {
    if spec == "feeder", let id = DriverClient.feederDeviceID() { return id }
    if spec.hasPrefix("mic:"), let slot = Int(spec.dropFirst(4)) {
        guard let id = DriverClient.micDeviceID(slot: slot) else { throw ProbeError(description: "no virtual mic in slot \(slot)") }
        return id
    }
    if let id = HAL.device(uid: spec) { return id }
    let matches = DeviceCatalog.devices().filter { $0.name.localizedCaseInsensitiveContains(spec) }
    guard let first = matches.first else { throw ProbeError(description: "no device matches \"\(spec)\"") }
    if matches.count > 1 {
        print("note: \"\(spec)\" matches \(matches.map(\.name)); using \(first.name)")
    }
    return first.id
}

func runLoop(seconds: Double, every interval: Double = 0.05, _ body: () -> Void) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        body()
        Thread.sleep(forTimeInterval: interval)
    }
    body()
}

func describe(_ f: AudioStreamBasicDescription) -> String {
    let isFloat = f.mFormatFlags & kAudioFormatFlagIsFloat != 0
    let interleaved = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
    return "\(Int(f.mSampleRate)) Hz, \(f.mChannelsPerFrame) ch, \(f.mBitsPerChannel)-bit \(isFloat ? "float" : "int"), \(interleaved ? "interleaved" : "non-interleaved")"
}

// MARK: - commands

func list() {
    var devices = DeviceCatalog.devices()
    if let feeder = DriverClient.feederDeviceID(), let dev = AudioDevice.load(feeder) {
        devices.append(dev)
    }
    for d in devices {
        let hidden = (HAL.getUInt32(d.id, kAudioDevicePropertyIsHidden) ?? 0) != 0
        print("\(d.name)\(hidden ? " [hidden]" : "")")
        print("   uid=\(d.uid) in=\(d.inputChannels) out=\(d.outputChannels) rate=\(Int(d.nominalRate)) running=\(AudioDevice.isRunningSomewhere(d.id))")
    }
}

func info(_ spec: String) throws {
    let id = try resolveDevice(spec)
    guard let d = AudioDevice.load(id) else { throw ProbeError(description: "device vanished") }
    print("\(d.name)  uid=\(d.uid)")
    let transport = HAL.getUInt32(id, kAudioDevicePropertyTransportType) ?? 0
    print("transport=\(fourCC(OSStatus(bitPattern: transport))) clockDomain=\(HAL.getUInt32(id, kAudioDevicePropertyClockDomain) ?? 0) hidden=\(HAL.getUInt32(id, kAudioDevicePropertyIsHidden) ?? 0)")
    let range = (try? HAL.get(id, kAudioDevicePropertyBufferFrameSizeRange, initial: AudioValueRange())) ?? AudioValueRange()
    print("buffer=\(HAL.getUInt32(id, kAudioDevicePropertyBufferFrameSize) ?? 0) frames (range \(Int(range.mMinimum))–\(Int(range.mMaximum)))")
    let rates = HAL.getArray(id, kAudioDevicePropertyAvailableNominalSampleRates, of: AudioValueRange.self, zero: AudioValueRange())
    print("rate=\(Int(d.nominalRate)) available=\(rates.map { $0.mMinimum == $0.mMaximum ? "\(Int($0.mMinimum))" : "\(Int($0.mMinimum))–\(Int($0.mMaximum))" })")
    for (label, scope) in [("input", kAudioObjectPropertyScopeInput), ("output", kAudioObjectPropertyScopeOutput)] {
        let streams = HAL.objectIDs(id, kAudioDevicePropertyStreams, scope)
        guard !streams.isEmpty else { continue }
        print("\(label): latency=\(HAL.getUInt32(id, kAudioDevicePropertyLatency, scope) ?? 0) safety=\(HAL.getUInt32(id, kAudioDevicePropertySafetyOffset, scope) ?? 0)")
        for s in streams {
            if let v = try? HAL.get(s, kAudioStreamPropertyVirtualFormat, initial: AudioStreamBasicDescription()) {
                print("  stream \(s) virtual:  \(describe(v))")
            }
            if let p = try? HAL.get(s, kAudioStreamPropertyPhysicalFormat, initial: AudioStreamBasicDescription()) {
                print("  stream \(s) physical: \(describe(p))")
            }
            let available = HAL.getArray(s, kAudioStreamPropertyAvailablePhysicalFormats,
                                         of: AudioStreamRangedDescription.self, zero: AudioStreamRangedDescription())
            let layouts = Set(available.map { "\($0.mFormat.mChannelsPerFrame)ch/\($0.mFormat.mBitsPerChannel)bit" })
            print("  stream \(s) available physical: \(layouts.sorted())")
        }
    }
}

func requirePlugin() throws -> AudioObjectID {
    guard let plugin = DriverClient.pluginID() else { throw ProbeError(description: "EasyVirtualAudio driver is not installed") }
    return plugin
}

func config() throws {
    let plugin = try requirePlugin()
    let sets = arguments.dropFirst()
    if !sets.isEmpty {
        let mics = try sets.map { arg -> MicSlotConfig in
            let parts = arg.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, let slot = Int(parts[0]) else { throw ProbeError(description: "expected SLOT=NAME, got \(arg)") }
            return MicSlotConfig(slot: slot, name: String(parts[1]))
        }
        try DriverClient.setConfig(plugin: plugin, mics)
        Thread.sleep(forTimeInterval: 0.3)
    }
    if let v = DriverClient.version(plugin: plugin) {
        print("driver \(v.version) (protocol \(v.protocolVersion), build \(v.build))")
    }
    for mic in DriverClient.config(plugin: plugin) {
        print("slot \(mic.slot): \(mic.name)  uid=\(mic.uid)  device=\(DriverClient.micDeviceID(slot: mic.slot).map(String.init) ?? "-")")
    }
}

func status() throws {
    let plugin = try requirePlugin()
    guard let s = DriverClient.status(plugin: plugin) else { throw ProbeError(description: "no status") }
    print("feederRunning=\(s.feederRunning) framesWritten=\(s.framesWritten)")
    for m in s.mics {
        print("slot \(m.slot): running=\(m.running) clients=\(m.clientBundleIDs) read=\(m.readFrames) gaps=\(m.gapFrames) gapsWhileFeeding=\(m.gapFramesWhileFeeding)")
    }
}

func procs() {
    for p in HAL.objectIDs(HAL.system, kAudioHardwarePropertyProcessObjectList) {
        let input = HAL.getUInt32(p, kAudioProcessPropertyIsRunningInput) ?? 0
        let output = HAL.getUInt32(p, kAudioProcessPropertyIsRunningOutput) ?? 0
        guard input != 0 || output != 0 else { continue }
        func names(_ scope: AudioObjectPropertyScope) -> [String] {
            HAL.objectIDs(p, kAudioProcessPropertyDevices, scope).map { HAL.getString($0, kAudioObjectPropertyName) ?? "?" }
        }
        let bundle = HAL.getString(p, kAudioProcessPropertyBundleID) ?? "?"
        let pid = HAL.getUInt32(p, kAudioProcessPropertyPID) ?? 0
        print("\(bundle) pid=\(pid) input=\(input != 0 ? names(kAudioObjectPropertyScopeInput) : []) output=\(output != 0 ? names(kAudioObjectPropertyScopeOutput) : [])")
    }
}

func loopback() throws {
    let seconds = option("--seconds", default: 10)
    let plugin = try requirePlugin()
    guard let feeder = DriverClient.feederDeviceID() else { throw ProbeError(description: "feeder device not found") }
    if DriverClient.status(plugin: plugin)?.feederRunning == true {
        throw ProbeError(description: "the feeder is already in use (quit EasyVirtualAudio first)")
    }
    let mics = DriverClient.config(plugin: plugin)
    guard !mics.isEmpty else { throw ProbeError(description: "no virtual mics configured") }

    func freq(slot: Int, side: Int) -> Double { Double(300 + 110 * slot) * (side == 0 ? 1.0 : 1.5) }
    var hz = [Double](repeating: 0, count: 16)
    for s in 0..<8 { hz[2 * s] = freq(slot: s, side: 0); hz[2 * s + 1] = freq(slot: s, side: 1) }

    var err: OSStatus = 0
    guard let writer = daf_tone_writer_start(feeder, hz, 16, 0.5, &err) else { throw HALError(err, "feeder tone writer") }
    defer { daf_tone_writer_stop(writer) }

    struct Probe { var mic: MicSlotConfig; var rec: OpaquePointer; var checks: [daf_tone_check]; var skip: Int }
    var probes: [Probe] = []
    for mic in mics {
        guard let id = DriverClient.micDeviceID(slot: mic.slot) else { continue }
        guard let rec = daf_recorder_start(id, 1 << 17, &err) else { throw HALError(err, "record \(mic.name)") }
        var checks = [daf_tone_check(), daf_tone_check()]
        for side in 0..<2 { daf_tone_check_init(&checks[side], freq(slot: mic.slot, side: side), 48000, 0.5) }
        probes.append(Probe(mic: mic, rec: rec, checks: checks, skip: 24000))
    }
    defer { probes.forEach { daf_recorder_stop($0.rec) } }

    var buffer = [Float](repeating: 0, count: 8192 * 2)
    runLoop(seconds: seconds) {
        for i in probes.indices {
            while true {
                let n = Int(daf_recorder_read(probes[i].rec, &buffer, 8192))
                if n == 0 { break }
                var start = 0
                if probes[i].skip > 0 {
                    start = min(n, probes[i].skip)
                    probes[i].skip -= start
                }
                guard start < n else { continue }
                buffer.withUnsafeBufferPointer { b in
                    guard let base = b.baseAddress else { return }
                    for side in 0..<2 {
                        daf_tone_check_feed(&probes[i].checks[side], base + start * 2 + side, UInt32(n - start), 2)
                    }
                }
            }
        }
    }

    var failed = false
    for i in probes.indices {
        for side in 0..<2 {
            let expected = freq(slot: probes[i].mic.slot, side: side)
            let measured = daf_tone_check_take_frequency(&probes[i].checks[side], 48000)
            let c = probes[i].checks[side]
            let ok = abs(measured - expected) < 0.5 && c.glitches == 0 && c.dropouts == 0 && c.samples > 0
            failed = failed || !ok
            print("\(ok ? "PASS" : "FAIL") \(probes[i].mic.name) \(side == 0 ? "L" : "R"): expected \(expected) Hz, measured \(String(format: "%.3f", measured)) Hz, glitches \(c.glitches), dropouts \(c.dropouts), samples \(c.samples)")
        }
    }
    try status()
    if failed { exit(1) }
}

func discordEmu(_ spec: String) throws {
    let seconds = option("--seconds", default: 10)
    let id = try resolveDevice(spec)
    var err: OSStatus = 0
    guard let rec = daf_recorder_start(id, 1 << 16, &err) else { throw HALError(err, "record") }
    defer { daf_recorder_stop(rec) }
    let channels = Int(daf_recorder_channels(rec))
    let emu = UnsafeMutablePointer<daf_discord_emu>.allocate(capacity: 1)
    defer { emu.deallocate() }
    daf_discord_emu_init(emu, UInt32(channels))
    var buffer = [Float](repeating: 0, count: 4096 * channels)
    var out = [Float](repeating: 0, count: 480 * channels)
    var buffered = 0
    runLoop(seconds: seconds, every: 0.01) {
        while true {
            let n = Int(daf_recorder_read(rec, &buffer, 4096))
            if n == 0 { break }
            daf_discord_emu_write(emu, buffer, UInt32(n))
            buffered += n
            while buffered >= 960 {
                buffered -= Int(daf_discord_emu_read(emu, &out, 480))
            }
        }
    }
    let events = emu.pointee.misalign_events
    print("\(channels)-channel device: \(events) channel misalignments in \(Int(seconds)) s (\(String(format: "%.2f", Double(events) / seconds))/s)")
    print(events == 0 ? "Discord's legacy capture path would stay aligned on this device." :
        "Discord's legacy capture path would rotate channels on this device (the stutter bug).")
}

func timing(_ spec: String) throws {
    let seconds = option("--seconds", default: 30)
    let id = try resolveDevice(spec)
    var err: OSStatus = 0
    guard let rec = daf_recorder_start(id, 1 << 16, &err) else { throw HALError(err, "record") }
    defer { daf_recorder_stop(rec) }
    var sink = [Float](repeating: 0, count: 8192 * Int(daf_recorder_channels(rec)))
    runLoop(seconds: seconds, every: 0.05) { while daf_recorder_read(rec, &sink, 8192) > 0 {} }
    var t = daf_recorder_timing()
    daf_recorder_get_timing(rec, &t)
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    let ticksPerSecond = 1e9 * Double(tb.denom) / Double(tb.numer)
    let rate = (try? HAL.get(id, kAudioDevicePropertyNominalSampleRate, initial: Float64(0))) ?? 0
    let elapsed = Double(t.last_host_time - t.first_host_time) / ticksPerSecond
    let measured = elapsed > 0 ? (t.last_sample_time - t.first_sample_time) / elapsed : 0
    print("cycles=\(t.cycles) frames=\(t.frames) block=\(t.block_min)–\(t.block_max) discontinuities=\(t.discontinuities) overflows=\(t.overflows)")
    print("rate scalar valid in \(t.rate_scalar_valid)/\(t.cycles) cycles; min \(String(format: "%.1f", (t.rate_scalar_min - 1) * 1e6)) ppm, max \(String(format: "%.1f", (t.rate_scalar_max - 1) * 1e6)) ppm, last \(String(format: "%.1f", (t.rate_scalar_last - 1) * 1e6)) ppm")
    print("measured rate from timestamps: \(String(format: "%.3f", measured)) Hz (\(String(format: "%+.1f", (measured / rate - 1) * 1e6)) ppm vs \(Int(rate)))")
}

func toneCheck(_ spec: String) throws {
    let channel = Int(option("--channel", default: 0))
    let hz = option("--hz", default: 997)
    let seconds = option("--seconds", default: 60)
    let report = option("--report", default: 10)
    let id = try resolveDevice(spec)
    var err: OSStatus = 0
    guard let rec = daf_recorder_start(id, 1 << 17, &err) else { throw HALError(err, "record") }
    defer { daf_recorder_stop(rec) }
    let channels = Int(daf_recorder_channels(rec))
    guard channel < channels else { throw ProbeError(description: "device has \(channels) channels") }
    let rate = (try? HAL.get(id, kAudioDevicePropertyNominalSampleRate, initial: Float64(0))) ?? 48000
    var check = daf_tone_check()
    daf_tone_check_init(&check, hz, rate, 0.5)
    var buffer = [Float](repeating: 0, count: 8192 * channels)
    var skip = Int(rate / 2) // settle
    var nextReport = Date().addingTimeInterval(report)
    let start = Date()
    runLoop(seconds: seconds, every: 0.05) {
        while true {
            let n = Int(daf_recorder_read(rec, &buffer, 8192))
            if n == 0 { break }
            let first = min(n, skip)
            skip -= first
            if first < n {
                buffer.withUnsafeBufferPointer { b in
                    guard let base = b.baseAddress else { return }
                    daf_tone_check_feed(&check, base + first * channels + channel, UInt32(n - first), UInt32(channels))
                }
            }
        }
        if Date() >= nextReport {
            nextReport = nextReport.addingTimeInterval(report)
            let f = daf_tone_check_take_frequency(&check, rate)
            print(String(format: "t=%5.0fs glitches=%llu dropouts=%llu freq=%.4f Hz (%+.2f ppm) peak=%.3f maxResidual=%.5f",
                         Date().timeIntervalSince(start), check.glitches, check.dropouts, f, (f / hz - 1) * 1e6, check.peak, check.max_residual))
        }
    }
    var t = daf_recorder_timing()
    daf_recorder_get_timing(rec, &t)
    print("summary: glitches=\(check.glitches) dropouts=\(check.dropouts) samples=\(check.samples) recorder overflows=\(t.overflows) discontinuities=\(t.discontinuities)")
    if check.glitches > 0 || check.dropouts > 0 || check.samples == 0 { exit(1) }
}

// MARK: - main

do {
    guard let command = arguments.first else {
        print("usage: eva-probe list | info <dev> | config [SLOT=NAME…] | status | procs | loopback | discord-emu <dev> | timing <dev> | tone-check <dev>")
        exit(2)
    }
    switch command {
    case "list": list()
    case "info": try info(arguments.count > 1 ? arguments[1] : "")
    case "config": try config()
    case "status": try status()
    case "procs": procs()
    case "loopback": try loopback()
    case "discord-emu": try discordEmu(arguments.count > 1 ? arguments[1] : "")
    case "timing": try timing(arguments.count > 1 ? arguments[1] : "")
    case "tone-check": try toneCheck(arguments.count > 1 ? arguments[1] : "")
    default:
        print("unknown command \(command)")
        exit(2)
    }
} catch {
    print("error: \(error)")
    exit(1)
}
