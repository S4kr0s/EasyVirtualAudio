import CoreAudio
import DAFEngine
import DAFShared
import Foundation

public enum DriverState: Equatable, Sendable {
    case missing, incompatible(installed: String), outdated(installed: String), ok(version: String)
    public var isUsable: Bool { switch self { case .ok, .outdated: true; case .missing, .incompatible: false } }
}
public enum CapturePhase: Equatable, Sendable { case stopped, running, cooldown, failed(String) }
public enum Transport: Equatable, Sendable { case sharedMemory, feeder }

public struct MicSlotState: Equatable, Sendable, Identifiable {
    public var id: Int { slot }
    public var slot: Int; public var name: String; public var deviceID: AudioObjectID?; public var inUse: Bool; public var clients: [String]
}
public struct SourceState: Equatable, Sendable {
    public var uid, name: String; public var connected: Bool; public var channelNames: [String]; public var sampleRate: Double
}
public struct MonitorState: Equatable, Sendable { public var deviceName: String?; public var outputChannels: Int; public var active: Bool }

public struct CoordinatorState: Equatable, Sendable {
    public var outputs: [AudioDevice] = [], defaultOutputName: String?
    public var monitor = MonitorState(deviceName: nil, outputChannels: 0, active: false)
    public var transport: Transport?, driver: DriverState = .missing, driverInstalled = false
    public var mics: [MicSlotState] = [], sources: [AudioDevice] = [], source: SourceState?
    public var permission: MicPermission = .notDetermined, phase: CapturePhase = .stopped
    public var config = AppConfig(), routing = RoutingMatrix(), lastError: String?, asleep = false
    public init() {}
    public var anyMicInUse: Bool { mics.contains { $0.inUse } }
}

public final class CaptureCoordinator: @unchecked Sendable {
    public let engine = Engine()
    private let queue = DispatchQueue(label: "de.sakros.EasyVirtualAudio.control", qos: .userInitiated)
    private let store: ConfigStore, saveDebounce: TimeInterval
    private var config: AppConfig, configDirty = false, metersVisible = false, asleep = false
    private var saveWorkItem, pending: DispatchWorkItem?
    private var listeners: ListenerSet?, power: PowerEvents?, onState: (@Sendable (CoordinatorState) -> Void)?

    private struct Session: Equatable {
        enum Sink: Equatable { case shared(generation: UInt64), feeder(AudioObjectID, bufferFrames: Int) }
        var sourceID: AudioObjectID; var rate: Double; var channels: Int; var sink: Sink
    }
    private struct MonitorTarget: Equatable { var device: AudioObjectID; var channel: Int; var rate: Double }

    private var phase: CapturePhase = .stopped, session: Session?, cooldownUntil, retryAt: DispatchTime?
    private var failures = 0, inputCount = 0, activity: NSObjectProtocol?, lastError: String?
    private var micSlots: [MicSlotConfig] = [], channelNameCache: [AudioObjectID: [String]] = [:]
    private var sharedRing: SharedRing?, appliedMonitor: MonitorTarget?, lastState: CoordinatorState?
    private static let cooldown = 5.0, backoff = [1.0, 2.0, 5.0]

    public init(store: ConfigStore = ConfigStore(), saveDebounce: TimeInterval = 0.4) {
        self.store = store; self.saveDebounce = max(0, saveDebounce); config = store.load()
    }
    deinit {
        pending?.cancel(); saveWorkItem?.cancel(); flushLocked()
        listeners?.removeAll(); stopEngine(); sharedRing = nil
    }

    public func start(onState: @escaping @Sendable (CoordinatorState) -> Void) {
        let l = ListenerSet(queue: queue) { [weak self] in self?.handleListener($0) }
        let p = PowerEvents { [weak self] a in guard let self else { return }; self.queue.async { self.setAsleep(a) } }
        queue.async { self.onState = onState; self.listeners = l; self.power = p; self.reconcile() }
    }

    public func flush() { queue.sync { self.flushLocked() } }
    public func refresh() { queue.async { self.reconcile() } }
    public func clearError() { queue.async { self.lastError = nil; self.publish() } }
    public func setTestTone(channel: Int?, hz: Double = 997) { engine.setTestTone(channel: channel, hz: hz) }

    private func updateConfig(reconcile: Bool = true, push: Bool = false, _ edit: @escaping @Sendable (inout AppConfig) -> Void) {
        queue.async {
            let before = self.config; edit(&self.config)
            if self.config != before { self.markConfigDirty() }
            if push { self.pushParams() }
            if reconcile { self.reconcile() } else { self.publish() }
        }
    }

    public func setSource(uid: String) { updateConfig { $0.sourceUID = uid } }
    public func setAlwaysOn(_ on: Bool) { updateConfig { $0.alwaysOn = on } }
    public func setLiveMetersWhenIdle(_ on: Bool) { updateConfig { $0.liveMetersWhenIdle = on } }
    public func setFeederBufferFrames(_ frames: Int) { updateConfig { $0.feederBufferFrames = frames } }
    public func setMonitorDevice(uid: String?) { updateConfig { $0.monitorDeviceUID = uid; $0.monitorChannelOffset = 0 } }
    public func setMonitorChannelOffset(_ offset: Int) { updateConfig { $0.monitorChannelOffset = max(0, offset) } }
    public func setMonitorGain(dB: Double) { updateConfig(reconcile: false, push: true) { $0.monitorGainDB = min(max(dB, RoutingMatrix.minGainDB), 12) } }
    public func updateRouting(_ matrix: RoutingMatrix) { updateConfig(reconcile: false, push: true) { if let uid = $0.sourceUID { $0.routing[uid] = matrix } } }
    public func setMetersVisible(_ v: Bool) { queue.async { guard self.metersVisible != v else { return }; self.metersVisible = v; self.reconcile() } }
    public func setMonitored(slot: Int, _ on: Bool) {
        updateConfig(reconcile: true, push: true) { var s = Set($0.monitoredSlots); if on { s.insert(slot) } else { s.remove(slot) }; $0.monitoredSlots = s.sorted() }
    }

    public func addMic(name: String? = nil) {
        queue.async {
            guard let free = (0..<DriverClient.maxSlots).first(where: { s in !self.micSlots.contains { $0.slot == s } })
            else { return self.fail(String(localized: "All \(DriverClient.maxSlots) virtual mics are in use.")) }
            var newName = name ?? MicSlotConfig.defaultName(free), n = 2
            while self.micSlots.contains(where: { $0.name == newName }) { newName = MicSlotConfig.defaultName(free) + " (\(n))"; n += 1 }
            self.writeMics(self.micSlots + [MicSlotConfig(slot: free, name: newName)])
        }
    }
    public func renameMic(slot: Int, to name: String) {
        queue.async { let t = name.trimmingCharacters(in: .whitespaces); self.writeMics(self.micSlots.map { $0.slot == slot ? MicSlotConfig(slot: slot, name: t) : $0 }) }
    }
    public func removeMic(slot: Int) {
        queue.async {
            self.writeMics(self.micSlots.filter { $0.slot != slot })
            let before = self.config
            for uid in self.config.routing.keys { self.config.routing[uid]?.clearSlot(slot) }
            if self.config != before { self.markConfigDirty() }
        }
    }

    private func markConfigDirty() {
        configDirty = true; saveWorkItem?.cancel()
        guard saveDebounce > 0 else { return flushLocked() }
        let item = DispatchWorkItem { [weak self] in self?.flushLocked() }; saveWorkItem = item
        queue.asyncAfter(deadline: .now() + saveDebounce, execute: item)
    }
    private func flushLocked() {
        saveWorkItem?.cancel(); saveWorkItem = nil
        guard configDirty else { return }; configDirty = false; store.save(config)
    }
    private func handleListener(_ key: ListenerSet.Key) {
        if key.object == HAL.system && key.selector == kAudioHardwarePropertyServiceRestarted {
            releaseSharedRing(stopAll: true); appliedMonitor = nil; listeners?.forgetAll(); channelNameCache.removeAll()
            return schedule(after: 0.5)
        }
        schedule(after: 0.05)
    }
    private func setAsleep(_ value: Bool) { asleep = value; if value { flushLocked(); reconcile() } else { schedule(after: 1.0) } }
    private func schedule(after s: Double) {
        pending?.cancel(); let item = DispatchWorkItem { [weak self] in self?.reconcile() }; pending = item
        queue.asyncAfter(deadline: .now() + s, execute: item)
    }
    private func scheduleAt(_ deadline: DispatchTime) {
        let now = DispatchTime.now()
        schedule(after: (deadline > now ? Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9 : 0) + 0.01)
    }
    private func fail(_ msg: String) { lastError = msg; publish() }
    private func writeMics(_ mics: [MicSlotConfig]) {
        guard let plugin = DriverClient.pluginID() else { return fail(String(localized: "The virtual mic driver is not installed.")) }
        do { try DriverClient.setConfig(plugin: plugin, mics.sorted { $0.slot < $1.slot }); lastError = nil }
        catch { fail(String(localized: "Couldn't update the virtual mics: \(userFacingDetail(error))")) }
    }
    private func driverState(plugin: AudioObjectID?, version: DriverVersion?) -> DriverState {
        guard plugin != nil else { return .missing }
        guard let v = version else { return .incompatible(installed: "unknown") }
        if v.protocolVersion != DriverClient.protocolVersion { return .incompatible(installed: v.version) }
        if let e = DriverInstaller.embeddedBuildID, e != v.build { return .outdated(installed: v.version) }
        return .ok(version: v.version)
    }
    private func releaseSharedRing(stopAll: Bool = false) {
        if stopAll || ({ if case .shared = session?.sink { return true }; return false }()) { stopEngine(); phase = .stopped }
        sharedRing = nil
    }

    private func reconcile() {
        pending?.cancel(); pending = nil
        let plugin = DriverClient.pluginID(), version = plugin.flatMap(DriverClient.version(plugin:))
        let driver = driverState(plugin: plugin, version: version), driverInstalled = DriverInstaller.isInstalled
        micSlots = plugin.map(DriverClient.config(plugin:)) ?? []
        let feederID = DriverClient.feederDeviceID(), allDevices = DeviceCatalog.devices()
        let byUID = Dictionary(uniqueKeysWithValues: allDevices.map { ($0.uid, $0) })
        let activeIDs = Set(allDevices.map(\.id)); channelNameCache = channelNameCache.filter { activeIDs.contains($0.key) }
        let sources = DeviceCatalog.sourceCandidates(in: allDevices), outputs = DeviceCatalog.outputCandidates(in: allDevices)
        if config.sourceUID == nil, let pref = DeviceCatalog.preferredSource(in: sources) { config.sourceUID = pref.uid; markConfigDirty() }
        let sourceUID = config.sourceUID, sourceDevice = sources.first { $0.uid == sourceUID }
        inputCount = min(sourceDevice?.inputChannels ?? 0, Int(DAF_MAX_INPUTS))

        let micFlags = micSlots.map { m -> (MicSlotConfig, AudioObjectID?, Bool) in
            let id = byUID[m.uid]?.id ?? DriverClient.micDeviceID(slot: m.slot)
            return (m, id, id.map(AudioDevice.isRunningSomewhere) ?? false)
        }
        let anyMicInUse = micFlags.contains { $0.2 }, runtime = anyMicInUse ? plugin.flatMap(DriverClient.status(plugin:)) : nil
        let mics = micFlags.map { m, id, inUse in
            MicSlotState(slot: m.slot, name: m.name, deviceID: id, inUse: inUse,
                         clients: runtime?.mics.first { $0.slot == m.slot }?.clientBundleIDs ?? [])
        }
        if let uid = sourceUID, inputCount > 0 {
            var m = config.matrix(for: uid)
            if m.ensureDefaults(slots: micSlots.map(\.slot), inputCount: inputCount) { config.routing[uid] = m; markConfigDirty() }
        }

        let permission = Permissions.microphone()
        var sink: Session.Sink?
        if let version, version.supportsSharedMemory, let gen = version.shmGeneration {
            if sharedRing?.generation != gen { releaseSharedRing(); sharedRing = SharedRing() }
            if sharedRing?.generation == gen { sink = .shared(generation: gen) }
        } else if sharedRing != nil { releaseSharedRing() }
        if sink == nil, let feederID { sink = .feeder(feederID, bufferFrames: config.feederBufferFrames) }

        let defOutID = try? HAL.get(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioObjectID(0))
        let defOut = outputs.first { $0.id == defOutID }
        let monDev = config.monitorDeviceUID.flatMap { uid in outputs.first { $0.uid == uid } } ?? (config.monitorDeviceUID == nil ? defOut : nil)
        let monTarget = (!config.monitoredSlots.isEmpty ? monDev : nil).map {
            MonitorTarget(device: $0.id, channel: config.monitorChannelOffset < $0.outputChannels ? config.monitorChannelOffset : 0, rate: $0.nominalRate)
        }

        let demand = config.alwaysOn || anyMicInUse || (metersVisible && config.liveMetersWhenIdle) || monTarget != nil
        let desired: Session? = (driver.isUsable && permission == .authorized && !asleep)
            ? sink.flatMap { s in sourceDevice.map { Session(sourceID: $0.id, rate: $0.nominalRate, channels: $0.inputChannels, sink: s) } } : nil
        let now = DispatchTime.now()
        switch phase {
        case .running, .cooldown:
            guard let desired else { stopEngine(); phase = .stopped; break }
            if desired != session { stopEngine(); startEngine(desired) }
            else if demand { phase = .running; cooldownUntil = nil }
            else {
                if phase == .running { phase = .cooldown; cooldownUntil = now + Self.cooldown }
                if let until = cooldownUntil { if now >= until { stopEngine(); phase = .stopped } else { scheduleAt(until) } }
            }
        case .stopped, .failed:
            guard demand, let desired else { if case .failed = phase, !demand { phase = .stopped }; break }
            if let retryAt, now < retryAt { scheduleAt(retryAt) } else { startEngine(desired) }
        }

        if monTarget != appliedMonitor {
            do { try engine.setMonitor(device: monTarget?.device, channel: monTarget?.channel ?? 0) }
            catch { lastError = String(localized: "Couldn't start monitoring: \(userFacingDetail(error))") }
            appliedMonitor = monTarget
        }

        var keys: Set<ListenerSet.Key> = [
            .init(HAL.system, kAudioHardwarePropertyDevices), .init(HAL.system, kAudioHardwarePropertyPlugInList),
            .init(HAL.system, kAudioHardwarePropertyServiceRestarted), .init(HAL.system, kAudioHardwarePropertyDefaultOutputDevice),
        ]
        if let d = monDev, monTarget != nil { keys.formUnion([.init(d.id, kAudioDevicePropertyDeviceIsAlive), .init(d.id, kAudioDevicePropertyNominalSampleRate)]) }
        if let plugin { keys.insert(.init(plugin, AudioObjectPropertySelector(DAF_PROP_CONFIG))) }
        if let feederID { keys.insert(.init(feederID, kAudioDevicePropertyDeviceIsAlive)) }
        for m in mics { if let id = m.deviceID { keys.formUnion([.init(id, kAudioDevicePropertyDeviceIsRunningSomewhere), .init(id, kAudioDevicePropertyDeviceIsAlive)]) } }
        if let src = sourceDevice {
            keys.formUnion([.init(src.id, kAudioDevicePropertyDeviceIsAlive), .init(src.id, kAudioDevicePropertyNominalSampleRate),
                            .init(src.id, kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)])
        }
        listeners?.update(to: keys)

        let sourceState: SourceState? = sourceUID.map { uid in
            guard let dev = sourceDevice else { return SourceState(uid: uid, name: config.sourceName ?? uid, connected: false, channelNames: [], sampleRate: 0) }
            let names = channelNameCache[dev.id] ?? AudioDevice.inputChannelNames(dev.id, count: inputCount)
            channelNameCache[dev.id] = names
            if config.sourceName != dev.name { config.sourceName = dev.name; markConfigDirty() }
            return SourceState(uid: uid, name: dev.name, connected: true, channelNames: names, sampleRate: dev.nominalRate)
        }
        let transport: Transport? = if case .shared? = session?.sink { .sharedMemory } else if session != nil { .feeder } else { nil }
        var s = CoordinatorState()
        s.outputs = outputs; s.defaultOutputName = defOut?.name; s.transport = transport; s.driver = driver; s.driverInstalled = driverInstalled
        s.monitor = MonitorState(deviceName: monDev?.name, outputChannels: monDev?.outputChannels ?? 0, active: engine.isMonitoring)
        s.mics = mics; s.sources = sources; s.source = sourceState; s.permission = permission; s.phase = phase
        s.config = config; s.routing = config.matrix(for: sourceUID); s.lastError = lastError; s.asleep = asleep
        lastState = s; onState?(s)
    }

    private func publish() {
        guard var s = lastState else { return }
        s.config = config; s.routing = config.matrix(for: config.sourceUID)
        s.lastError = lastError; s.phase = phase; s.monitor.active = engine.isMonitoring
        lastState = s; onState?(s)
    }

    private func pushParams() {
        engine.publish(ParamsBuilder.build(matrix: config.matrix(for: config.sourceUID), activeSlots: Set(micSlots.map(\.slot)),
                                           inputCount: inputCount, monitoredSlots: Set(config.monitoredSlots), monitorGainDB: config.monitorGainDB))
    }

    private func startEngine(_ desired: Session) {
        pushParams()
        do {
            switch desired.sink {
            case .shared:
                guard let ring = sharedRing else { throw HALError(kAudioHardwareNotRunningError, "shared ring") }
                try engine.startPush(source: desired.sourceID, ring: ring)
            case let .feeder(id, buf):
                try engine.start(source: desired.sourceID, feeder: id, feederBufferFrames: buf)
            }
            session = desired; phase = .running; cooldownUntil = nil; retryAt = nil; failures = 0
            activity = activity ?? ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep], reason: "Routing audio to the virtual microphones")
        } catch {
            session = nil; failures += 1
            let next = DispatchTime.now() + Self.backoff[min(failures - 1, Self.backoff.count - 1)]
            retryAt = next; phase = .failed(String(localized: "Couldn't start audio: \(userFacingDetail(error))")); scheduleAt(next)
        }
    }

    private func stopEngine() {
        engine.stop(); session = nil; cooldownUntil = nil
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
    }
}
