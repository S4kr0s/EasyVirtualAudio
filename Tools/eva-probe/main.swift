// eva-probe — hardware diagnostics CLI for EasyVirtualAudio.
import CoreAudio
import DAFCore
import DAFEngine
import DAFProbe
import DAFShared
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
struct ProbeError: Error, CustomStringConvertible { let description: String }
nonisolated(unsafe) var arguments = Array(CommandLine.arguments.dropFirst())

func option(_ name: String, default value: Double) -> Double {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count, let v = Double(arguments[i + 1]) else { return value }
    arguments.removeSubrange(i...(i + 1)); return v
}
func requirePlugin() throws -> AudioObjectID {
    guard let p = DriverClient.pluginID() else { throw ProbeError(description: "EasyVirtualAudio driver is not installed") }; return p
}
func resolveDevice(_ spec: String) throws -> AudioObjectID {
    if spec == "feeder", let id = DriverClient.feederDeviceID() { return id }
    if spec.hasPrefix("mic:"), let slot = Int(spec.dropFirst(4)) {
        guard let id = DriverClient.micDeviceID(slot: slot) else { throw ProbeError(description: "no virtual mic in slot \(slot)") }; return id
    }
    if let id = HAL.device(uid: spec) { return id }
    let m = DeviceCatalog.devices().filter { $0.name.localizedCaseInsensitiveContains(spec) }
    guard let first = m.first else { throw ProbeError(description: "no device matches \"\(spec)\"") }
    if m.count > 1 { print("note: \"\(spec)\" matches \(m.map(\.name)); using \(first.name)") }
    return first.id
}
func withRecorder(_ id: AudioObjectID, cap: UInt32 = 1 << 16, op: String = "record", _ body: (OpaquePointer, Int) throws -> Void) throws {
    var err: OSStatus = 0
    guard let rec = daf_recorder_start(id, cap, &err) else { throw HALError(err, op) }
    defer { daf_recorder_stop(rec) }
    try body(rec, Int(daf_recorder_channels(rec)))
}
func drainSkipped(_ rec: OpaquePointer, _ buf: inout [Float], _ maxFrames: UInt32, _ skip: inout Int, _ onSlice: (UnsafePointer<Float>, UInt32) -> Void) {
    while case let n = Int(daf_recorder_read(rec, &buf, maxFrames)), n > 0 {
        let st = min(n, skip); skip -= st
        if st < n { buf.withUnsafeBufferPointer { if let base = $0.baseAddress { onSlice(base + st * (buf.count / Int(maxFrames)), UInt32(n - st)) } } }
    }
}
func runLoop(seconds: Double, every interval: Double = 0.05, _ body: () -> Void) {
    let end = Date().addingTimeInterval(seconds); while Date() < end { body(); Thread.sleep(forTimeInterval: interval) }; body()
}
func describe(_ f: AudioStreamBasicDescription) -> String {
    "\(Int(f.mSampleRate)) Hz, \(f.mChannelsPerFrame) ch, \(f.mBitsPerChannel)-bit \(f.mFormatFlags & kAudioFormatFlagIsFloat != 0 ? "float" : "int"), \(f.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0 ? "interleaved" : "non-interleaved")"
}

func list() {
    var devs = DeviceCatalog.devices()
    if let f = DriverClient.feederDeviceID().flatMap(AudioDevice.load) { devs.append(f) }
    for d in devs {
        print("\(d.name)\((HAL.getUInt32(d.id, kAudioDevicePropertyIsHidden) ?? 0) != 0 ? " [hidden]" : "")\n   uid=\(d.uid) in=\(d.inputChannels) out=\(d.outputChannels) rate=\(Int(d.nominalRate)) running=\(AudioDevice.isRunningSomewhere(d.id))")
    }
}

func info(_ spec: String) throws {
    let id = try resolveDevice(spec)
    guard let d = AudioDevice.load(id) else { throw ProbeError(description: "device vanished") }
    let tr = HAL.getUInt32(id, kAudioDevicePropertyTransportType) ?? 0
    let rng = (try? HAL.get(id, kAudioDevicePropertyBufferFrameSizeRange, initial: AudioValueRange())) ?? AudioValueRange()
    let rates = HAL.getArray(id, kAudioDevicePropertyAvailableNominalSampleRates, of: AudioValueRange.self, zero: AudioValueRange())
    print("\(d.name)  uid=\(d.uid)\ntransport=\(fourCC(OSStatus(bitPattern: tr))) clockDomain=\(HAL.getUInt32(id, kAudioDevicePropertyClockDomain) ?? 0) hidden=\(HAL.getUInt32(id, kAudioDevicePropertyIsHidden) ?? 0)")
    print("buffer=\(HAL.getUInt32(id, kAudioDevicePropertyBufferFrameSize) ?? 0) frames (range \(Int(rng.mMinimum))–\(Int(rng.mMaximum)))")
    print("rate=\(Int(d.nominalRate)) available=\(rates.map { $0.mMinimum == $0.mMaximum ? "\(Int($0.mMinimum))" : "\(Int($0.mMinimum))–\(Int($0.mMaximum))" })")
    for (label, scope) in [("input", kAudioObjectPropertyScopeInput), ("output", kAudioObjectPropertyScopeOutput)] {
        let streams = HAL.objectIDs(id, kAudioDevicePropertyStreams, scope); guard !streams.isEmpty else { continue }
        print("\(label): latency=\(HAL.getUInt32(id, kAudioDevicePropertyLatency, scope) ?? 0) safety=\(HAL.getUInt32(id, kAudioDevicePropertySafetyOffset, scope) ?? 0)")
        for s in streams {
            for (tag, sel) in [("virtual: ", kAudioStreamPropertyVirtualFormat), ("physical:", kAudioStreamPropertyPhysicalFormat)] {
                if let f = try? HAL.get(s, sel, initial: AudioStreamBasicDescription()) { print("  stream \(s) \(tag) \(describe(f))") }
            }
            let avail = HAL.getArray(s, kAudioStreamPropertyAvailablePhysicalFormats, of: AudioStreamRangedDescription.self, zero: AudioStreamRangedDescription())
            print("  stream \(s) available physical: \(Set(avail.map { "\($0.mFormat.mChannelsPerFrame)ch/\($0.mFormat.mBitsPerChannel)bit" }).sorted())")
        }
    }
}

func config() throws {
    let p = try requirePlugin(), sets = arguments.dropFirst()
    if !sets.isEmpty {
        try DriverClient.setConfig(plugin: p, try sets.map { arg in
            let parts = arg.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, let slot = Int(parts[0]) else { throw ProbeError(description: "expected SLOT=NAME, got \(arg)") }
            return MicSlotConfig(slot: slot, name: String(parts[1]))
        })
        Thread.sleep(forTimeInterval: 0.3)
    }
    if let v = DriverClient.version(plugin: p) { print("driver \(v.version) (protocol \(v.protocolVersion), build \(v.build))") }
    for m in DriverClient.config(plugin: p) { print("slot \(m.slot): \(m.name)  uid=\(m.uid)  device=\(DriverClient.micDeviceID(slot: m.slot).map(String.init) ?? "-")") }
}

func status() throws {
    guard let s = DriverClient.status(plugin: try requirePlugin()) else { throw ProbeError(description: "no status") }
    print("feederRunning=\(s.feederRunning) framesWritten=\(s.framesWritten)")
    for m in s.mics { print("slot \(m.slot): running=\(m.running) clients=\(m.clientBundleIDs) read=\(m.readFrames) gaps=\(m.gapFrames) gapsWhileFeeding=\(m.gapFramesWhileFeeding)") }
}

func procs() {
    for p in HAL.objectIDs(HAL.system, kAudioHardwarePropertyProcessObjectList) {
        let inp = HAL.getUInt32(p, kAudioProcessPropertyIsRunningInput) ?? 0, out = HAL.getUInt32(p, kAudioProcessPropertyIsRunningOutput) ?? 0
        guard inp != 0 || out != 0 else { continue }
        let names = { (sc: AudioObjectPropertyScope) in HAL.objectIDs(p, kAudioProcessPropertyDevices, sc).map { HAL.getString($0, kAudioObjectPropertyName) ?? "?" } }
        print("\(HAL.getString(p, kAudioProcessPropertyBundleID) ?? "?") pid=\(HAL.getUInt32(p, kAudioProcessPropertyPID) ?? 0) input=\(inp != 0 ? names(kAudioObjectPropertyScopeInput) : []) output=\(out != 0 ? names(kAudioObjectPropertyScopeOutput) : [])")
    }
}

func loopback() throws {
    let seconds = option("--seconds", default: 10), p = try requirePlugin()
    guard let feeder = DriverClient.feederDeviceID() else { throw ProbeError(description: "feeder device not found") }
    if DriverClient.status(plugin: p)?.feederRunning == true { throw ProbeError(description: "the feeder is already in use (quit EasyVirtualAudio first)") }
    let mics = DriverClient.config(plugin: p); guard !mics.isEmpty else { throw ProbeError(description: "no virtual mics configured") }
    let freq = { (s: Int, side: Int) in Double(300 + 110 * s) * (side == 0 ? 1.0 : 1.5) }
    var hz = (0..<16).map { freq($0 / 2, $0 % 2) }, err: OSStatus = 0
    guard let writer = daf_tone_writer_start(feeder, hz, 16, 0.5, &err) else { throw HALError(err, "feeder tone writer") }
    defer { daf_tone_writer_stop(writer) }
    var probes: [(mic: MicSlotConfig, rec: OpaquePointer, checks: [daf_tone_check], skip: Int)] = []
    for mic in mics {
        guard let id = DriverClient.micDeviceID(slot: mic.slot) else { continue }
        guard let rec = daf_recorder_start(id, 1 << 17, &err) else { throw HALError(err, "record \(mic.name)") }
        var checks = [daf_tone_check(), daf_tone_check()]
        for side in 0..<2 { daf_tone_check_init(&checks[side], freq(mic.slot, side), 48000, 0.5) }
        probes.append((mic, rec, checks, 24000))
    }
    defer { probes.forEach { daf_recorder_stop($0.rec) } }
    var buf = [Float](repeating: 0, count: 8192 * 2), failed = false
    runLoop(seconds: seconds) {
        for i in probes.indices {
            var skip = probes[i].skip
            drainSkipped(probes[i].rec, &buf, 8192, &skip) { base, n in
                for side in 0..<2 { daf_tone_check_feed(&probes[i].checks[side], base + side, n, 2) }
            }
            probes[i].skip = skip
        }
    }
    for i in probes.indices {
        for side in 0..<2 {
            let exp = freq(probes[i].mic.slot, side), meas = daf_tone_check_take_frequency(&probes[i].checks[side], 48000), c = probes[i].checks[side]
            let ok = abs(meas - exp) < 0.5 && c.glitches == 0 && c.dropouts == 0 && c.samples > 0; failed = failed || !ok
            print("\(ok ? "PASS" : "FAIL") \(probes[i].mic.name) \(side == 0 ? "L" : "R"): expected \(exp) Hz, measured \(String(format: "%.3f", meas)) Hz, glitches \(c.glitches), dropouts \(c.dropouts), samples \(c.samples)")
        }
    }
    try status(); if failed { exit(1) }
}

func discordEmu(_ spec: String) throws {
    let seconds = option("--seconds", default: 10)
    try withRecorder(try resolveDevice(spec)) { rec, ch in
        let emu = UnsafeMutablePointer<daf_discord_emu>.allocate(capacity: 1); defer { emu.deallocate() }
        daf_discord_emu_init(emu, UInt32(ch))
        var buf = [Float](repeating: 0, count: 4096 * ch), out = [Float](repeating: 0, count: 480 * ch), buffered = 0
        runLoop(seconds: seconds, every: 0.01) {
            while case let n = Int(daf_recorder_read(rec, &buf, 4096)), n > 0 {
                daf_discord_emu_write(emu, buf, UInt32(n)); buffered += n
                while buffered >= 960 { buffered -= Int(daf_discord_emu_read(emu, &out, 480)) }
            }
        }
        let ev = emu.pointee.misalign_events
        print("\(ch)-channel device: \(ev) channel misalignments in \(Int(seconds)) s (\(String(format: "%.2f", Double(ev) / seconds))/s)")
        print(ev == 0 ? "Discord's legacy capture path would stay aligned on this device." : "Discord's legacy capture path would rotate channels on this device (the stutter bug).")
    }
}

func timing(_ spec: String) throws {
    let seconds = option("--seconds", default: 30), id = try resolveDevice(spec)
    try withRecorder(id) { rec, ch in
        var sink = [Float](repeating: 0, count: 8192 * ch), t = daf_recorder_timing(), tb = mach_timebase_info_data_t()
        runLoop(seconds: seconds) { while daf_recorder_read(rec, &sink, 8192) > 0 {} }
        daf_recorder_get_timing(rec, &t); mach_timebase_info(&tb)
        let rate = (try? HAL.get(id, kAudioDevicePropertyNominalSampleRate, initial: Float64(0))) ?? 0
        let elapsed = Double(t.last_host_time - t.first_host_time) / (1e9 * Double(tb.denom) / Double(tb.numer))
        let meas = elapsed > 0 ? (t.last_sample_time - t.first_sample_time) / elapsed : 0
        print("cycles=\(t.cycles) frames=\(t.frames) block=\(t.block_min)–\(t.block_max) discontinuities=\(t.discontinuities) overflows=\(t.overflows)")
        print("rate scalar valid in \(t.rate_scalar_valid)/\(t.cycles) cycles; min \(String(format: "%.1f", (t.rate_scalar_min - 1) * 1e6)) ppm, max \(String(format: "%.1f", (t.rate_scalar_max - 1) * 1e6)) ppm, last \(String(format: "%.1f", (t.rate_scalar_last - 1) * 1e6)) ppm")
        print("measured rate from timestamps: \(String(format: "%.3f", meas)) Hz (\(String(format: "%+.1f", (meas / rate - 1) * 1e6)) ppm vs \(Int(rate)))")
    }
}

func toneCheck(_ spec: String) throws {
    let ch = Int(option("--channel", default: 0)), hz = option("--hz", default: 997), seconds = option("--seconds", default: 60), report = option("--report", default: 10), id = try resolveDevice(spec)
    try withRecorder(id, cap: 1 << 17) { rec, channels in
        guard ch < channels else { throw ProbeError(description: "device has \(channels) channels") }
        let rate = (try? HAL.get(id, kAudioDevicePropertyNominalSampleRate, initial: Float64(0))) ?? 48000
        var check = daf_tone_check(), buf = [Float](repeating: 0, count: 8192 * channels), skip = Int(rate / 2)
        daf_tone_check_init(&check, hz, rate, 0.5)
        let start = Date(); var nextReport = start.addingTimeInterval(report)
        runLoop(seconds: seconds) {
            drainSkipped(rec, &buf, 8192, &skip) { daf_tone_check_feed(&check, $0 + ch, $1, UInt32(channels)) }
            if Date() >= nextReport {
                nextReport = nextReport.addingTimeInterval(report)
                let f = daf_tone_check_take_frequency(&check, rate)
                print(String(format: "t=%5.0fs glitches=%llu dropouts=%llu freq=%.4f Hz (%+.2f ppm) peak=%.3f maxResidual=%.5f",
                             Date().timeIntervalSince(start), check.glitches, check.dropouts, f, (f / hz - 1) * 1e6, check.peak, check.max_residual))
            }
        }
        var t = daf_recorder_timing(); daf_recorder_get_timing(rec, &t)
        print("summary: glitches=\(check.glitches) dropouts=\(check.dropouts) samples=\(check.samples) recorder overflows=\(t.overflows) discontinuities=\(t.discontinuities)")
        if check.glitches > 0 || check.dropouts > 0 || check.samples == 0 { exit(1) }
    }
}

do {
    let arg = arguments.count > 1 ? arguments[1] : ""
    switch arguments.first {
    case "list": list(); case "info": try info(arg); case "config": try config(); case "status": try status()
    case "procs": procs(); case "loopback": try loopback(); case "discord-emu": try discordEmu(arg)
    case "timing": try timing(arg); case "tone-check": try toneCheck(arg)
    case let cmd?: print("unknown command \(cmd)"); exit(2)
    case nil: print("usage: eva-probe list | info <dev> | config [SLOT=NAME…] | status | procs | loopback | discord-emu <dev> | timing <dev> | tone-check <dev>"); exit(2)
    }
} catch { print("error: \(error)"); exit(1) }
