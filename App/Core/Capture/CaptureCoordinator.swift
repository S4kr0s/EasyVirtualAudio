import CoreAudio
import DAFEngine
import DAFShared
import Foundation

public enum DriverState: Equatable, Sendable {
    case missing
    case incompatible(installed: String)
    case outdated(installed: String)
    case ok(version: String)

    public var isUsable: Bool {
        switch self {
        case .ok, .outdated: return true
        case .missing, .incompatible: return false
        }
    }
}

public enum CapturePhase: Equatable, Sendable {
    case stopped
    case running
    case cooldown
    case failed(String)
}

public struct MicSlotState: Equatable, Sendable, Identifiable {
    public var id: Int { slot }
    public var slot: Int
    public var name: String
    public var deviceID: AudioObjectID?
    public var inUse: Bool
    public var clients: [String]
}

public struct SourceState: Equatable, Sendable {
    public var uid: String
    public var name: String
    public var connected: Bool
    public var channelNames: [String]
    public var sampleRate: Double
}

public enum Transport: Equatable, Sendable {
    case sharedMemory // the app writes the driver's ring: no audio output, invisible to screen capture
    case feeder       // fallback: output IOProc on the hidden feeder device
}

public struct MonitorState: Equatable, Sendable {
    public var deviceName: String?  // nil: no usable output device
    public var outputChannels: Int
    public var active: Bool         // the monitor IOProc is running
}

/// Everything the UI shows, published after every change.
public struct CoordinatorState: Equatable, Sendable {
    public var outputs: [AudioDevice] = []
    public var defaultOutputName: String?
    public var monitor = MonitorState(deviceName: nil, outputChannels: 0, active: false)
    public var transport: Transport?
    public var driver: DriverState = .missing
    public var driverInstalled = false
    public var mics: [MicSlotState] = []
    public var sources: [AudioDevice] = []
    public var source: SourceState?
    public var permission: MicPermission = .notDetermined
    public var phase: CapturePhase = .stopped
    public var config = AppConfig()
    public var routing = RoutingMatrix()
    public var lastError: String?
    public var asleep = false

    public init() {}

    public var anyMicInUse: Bool { mics.contains { $0.inUse } }
}

/// The app's control loop. Every HAL event marks the state dirty; `reconcile` re-reads the
/// facts (driver, devices, who is using the mics, permission, sleep) and moves the engine
/// towards the desired state. Capture runs only while something needs it: a virtual mic in
/// use (Discord), the "always on" setting, live monitoring, or visible meters.
///
/// All mutable state is confined to `queue`.
public final class CaptureCoordinator: @unchecked Sendable {
    public let engine = Engine()

    private let queue = DispatchQueue(label: "de.sakros.EasyVirtualAudio.control", qos: .userInitiated)
    private let store: ConfigStore
    private let saveDebounce: TimeInterval
    private var config: AppConfig
    private var configDirty = false
    private var saveWorkItem: DispatchWorkItem?
    private var listeners: ListenerSet?
    private var power: PowerEvents?
    private var onState: (@Sendable (CoordinatorState) -> Void)?

    private struct Session: Equatable {
        enum Sink: Equatable {
            case shared(generation: UInt64)
            case feeder(AudioObjectID, bufferFrames: Int)
        }
        var sourceID: AudioObjectID
        var rate: Double
        var channels: Int
        var sink: Sink
    }

    private struct MonitorTarget: Equatable {
        var device: AudioObjectID
        var channel: Int
        var rate: Double // a rate change needs a new monitor renderer
    }

    private var phase: CapturePhase = .stopped
    private var session: Session?
    private var cooldownUntil: DispatchTime?
    private var retryAt: DispatchTime?
    private var failures = 0
    private var metersVisible = false
    private var asleep = false
    private var activity: NSObjectProtocol?
    private var pending: DispatchWorkItem?
    private var lastError: String?
    private var micSlots: [MicSlotConfig] = []
    private var inputCount = 0
    private var channelNameCache: [AudioObjectID: [String]] = [:]
    private var sharedRing: SharedRing?
    private var appliedMonitor: MonitorTarget?
    private var lastState: CoordinatorState?

    private static let cooldown = 5.0
    private static let backoff = [1.0, 2.0, 5.0]

    public init(store: ConfigStore = ConfigStore(), saveDebounce: TimeInterval = 0.4) {
        self.store = store
        self.saveDebounce = max(0, saveDebounce)
        config = store.load()
    }

    deinit {
        pending?.cancel()
        saveWorkItem?.cancel()
        flushLocked()
        listeners?.removeAll()
        stopEngine()
        sharedRing = nil
    }

    public func start(onState: @escaping @Sendable (CoordinatorState) -> Void) {
        let listeners = ListenerSet(queue: queue) { [weak self] key in
            self?.handleListener(key)
        }
        let power = PowerEvents { [weak self] asleep in
            guard let self else { return }
            self.queue.async { self.setAsleep(asleep) }
        }
        queue.async {
            self.onState = onState
            self.listeners = listeners
            self.power = power
            self.reconcile()
        }
    }

    /// Flushes any pending debounced config write synchronously (called on app quit).
    public func flush() {
        queue.sync { self.flushLocked() }
    }

    // MARK: - Intents (any thread)

    public func refresh() { queue.async { self.reconcile() } }

    private func updateConfig(reconcile: Bool = true, push: Bool = false,
                              _ edit: @escaping @Sendable (inout AppConfig) -> Void) {
        queue.async {
            let before = self.config
            edit(&self.config)
            if self.config != before { self.markConfigDirty() }
            if push { self.pushParams() }
            if reconcile { self.reconcile() } else { self.publish() }
        }
    }

    public func setSource(uid: String) { updateConfig { $0.sourceUID = uid } }
    public func setAlwaysOn(_ on: Bool) { updateConfig { $0.alwaysOn = on } }
    public func setLiveMetersWhenIdle(_ on: Bool) { updateConfig { $0.liveMetersWhenIdle = on } }
    public func setFeederBufferFrames(_ frames: Int) { updateConfig { $0.feederBufferFrames = frames } }

    public func updateRouting(_ matrix: RoutingMatrix) {
        updateConfig(reconcile: false, push: true) { config in
            guard let uid = config.sourceUID else { return }
            config.routing[uid] = matrix
        }
    }

    public func setMetersVisible(_ visible: Bool) {
        queue.async {
            guard self.metersVisible != visible else { return }
            self.metersVisible = visible
            self.reconcile()
        }
    }

    public func setMonitored(slot: Int, _ on: Bool) {
        updateConfig(reconcile: true, push: true) { config in
            var slots = Set(config.monitoredSlots)
            if on { slots.insert(slot) } else { slots.remove(slot) }
            config.monitoredSlots = slots.sorted()
        }
    }

    public func setMonitorDevice(uid: String?) {
        updateConfig { config in
            config.monitorDeviceUID = uid
            config.monitorChannelOffset = 0
        }
    }

    public func setMonitorChannelOffset(_ offset: Int) {
        updateConfig { $0.monitorChannelOffset = max(0, offset) }
    }

    public func setMonitorGain(dB: Double) {
        updateConfig(reconcile: false, push: true) {
            $0.monitorGainDB = min(max(dB, RoutingMatrix.minGainDB), 12)
        }
    }

    public func setTestTone(channel: Int?, hz: Double = 997) {
        engine.setTestTone(channel: channel, hz: hz)
    }

    public func addMic(name: String? = nil) {
        queue.async {
            guard let free = (0..<DriverClient.maxSlots).first(where: { s in !self.micSlots.contains { $0.slot == s } })
            else {
                self.fail(String(localized: "All \(DriverClient.maxSlots) virtual mics are in use."))
                return
            }
            var newName = name ?? MicSlotConfig.defaultName(free)
            var n = 2
            while self.micSlots.contains(where: { $0.name == newName }) {
                newName = MicSlotConfig.defaultName(free) + " (\(n))"
                n += 1
            }
            self.writeMics(self.micSlots + [MicSlotConfig(slot: free, name: newName)])
        }
    }

    public func renameMic(slot: Int, to name: String) {
        queue.async {
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            self.writeMics(self.micSlots.map { $0.slot == slot ? MicSlotConfig(slot: slot, name: trimmed) : $0 })
        }
    }

    public func removeMic(slot: Int) {
        queue.async {
            self.writeMics(self.micSlots.filter { $0.slot != slot })
            let before = self.config
            for uid in self.config.routing.keys {
                self.config.routing[uid]?.clearSlot(slot)
            }
            if self.config != before { self.markConfigDirty() }
        }
    }

    public func clearError() {
        queue.async {
            self.lastError = nil
            self.publish()
        }
    }

    // MARK: - Persistence (debounced + dirty-checked)

    private func markConfigDirty() {
        configDirty = true
        saveWorkItem?.cancel()
        if saveDebounce <= 0 {
            flushLocked()
            return
        }
        let item = DispatchWorkItem { [weak self] in self?.flushLocked() }
        saveWorkItem = item
        queue.asyncAfter(deadline: .now() + saveDebounce, execute: item)
    }

    private func flushLocked() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        guard configDirty else { return }
        configDirty = false
        store.save(config)
    }

    // MARK: - Events

    private func handleListener(_ key: ListenerSet.Key) {
        if key.object == HAL.system && key.selector == kAudioHardwarePropertyServiceRestarted {
            // coreaudiod restarted (e.g. driver installed): every object ID is stale.
            releaseSharedRing(stopAll: true)
            appliedMonitor = nil
            listeners?.forgetAll()
            channelNameCache.removeAll()
            schedule(after: 0.5)
            return
        }
        schedule(after: 0.05)
    }

    private func setAsleep(_ value: Bool) {
        asleep = value
        if value {
            flushLocked()
            reconcile()
        } else {
            schedule(after: 1.0) // let devices come back first
        }
    }

    private func schedule(after seconds: Double) {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.reconcile() }
        pending = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func scheduleAt(_ deadline: DispatchTime) {
        let now = DispatchTime.now()
        let seconds = deadline > now ? Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9 : 0
        schedule(after: seconds + 0.01)
    }

    private func fail(_ message: String) {
        lastError = message
        publish()
    }

    private func writeMics(_ mics: [MicSlotConfig]) {
        guard let plugin = DriverClient.pluginID() else {
            fail(String(localized: "The virtual mic driver is not installed."))
            return
        }
        do {
            try DriverClient.setConfig(plugin: plugin, mics.sorted { $0.slot < $1.slot })
            lastError = nil
        } catch {
            fail(String(localized: "Couldn't update the virtual mics: \(userFacingDetail(error))"))
        }
        // The driver applies the change asynchronously and notifies 'dafC'; reconcile then.
    }

    // MARK: - Reconcile

    private func driverState(plugin: AudioObjectID?, version: DriverVersion?) -> DriverState {
        guard plugin != nil else { return .missing }
        guard let v = version else { return .incompatible(installed: "unknown") }
        if v.protocolVersion != DriverClient.protocolVersion { return .incompatible(installed: v.version) }
        if let embedded = DriverInstaller.embeddedBuildID, embedded != v.build {
            return .outdated(installed: v.version)
        }
        return .ok(version: v.version)
    }

    private func releaseSharedRing(stopAll: Bool = false) {
        if stopAll {
            stopEngine()
            phase = .stopped
        } else if case .shared = session?.sink {
            stopEngine() // never unmap a ring while the capture IOProc still writes to it
            phase = .stopped
        }
        sharedRing = nil
    }

    private func reconcile() {
        pending?.cancel()
        pending = nil

        // ---- facts (single HAL enumeration + single version query)
        let plugin = DriverClient.pluginID()
        let version = plugin.flatMap { DriverClient.version(plugin: $0) }
        let driver = driverState(plugin: plugin, version: version)
        let driverInstalled = DriverInstaller.isInstalled
        micSlots = plugin.map { DriverClient.config(plugin: $0) } ?? []
        let feederID = DriverClient.feederDeviceID()
        let allDevices = DeviceCatalog.devices()
        let devicesByUID = Dictionary(uniqueKeysWithValues: allDevices.map { ($0.uid, $0) })
        let activeIDs = Set(allDevices.map(\.id))
        channelNameCache = channelNameCache.filter { activeIDs.contains($0.key) }

        let sources = DeviceCatalog.sourceCandidates(in: allDevices)
        let outputs = DeviceCatalog.outputCandidates(in: allDevices)

        if config.sourceUID == nil, let preferred = DeviceCatalog.preferredSource(in: sources) {
            config.sourceUID = preferred.uid
            markConfigDirty()
        }
        let sourceUID = config.sourceUID
        let sourceDevice = sources.first { $0.uid == sourceUID }
        inputCount = min(sourceDevice?.inputChannels ?? 0, Int(DAF_MAX_INPUTS))

        // Only query driver status IPC when at least one mic is actively running (to show client app names).
        var micRunningFlags: [(MicSlotConfig, AudioObjectID?, Bool)] = []
        micRunningFlags.reserveCapacity(micSlots.count)
        for mic in micSlots {
            let id = devicesByUID[mic.uid]?.id ?? DriverClient.micDeviceID(slot: mic.slot)
            micRunningFlags.append((mic, id, id.map(AudioDevice.isRunningSomewhere) ?? false))
        }
        let anyMicInUse = micRunningFlags.contains { $0.2 }
        let runtime = anyMicInUse ? plugin.flatMap { DriverClient.status(plugin: $0) } : nil
        let mics: [MicSlotState] = micRunningFlags.map { mic, id, inUse in
            let clients = runtime?.mics.first { $0.slot == mic.slot }?.clientBundleIDs ?? []
            return MicSlotState(slot: mic.slot, name: mic.name, deviceID: id, inUse: inUse, clients: clients)
        }

        // New mics (or a new source) get default routing once.
        if let uid = sourceUID, inputCount > 0 {
            var matrix = config.matrix(for: uid)
            if matrix.ensureDefaults(slots: micSlots.map(\.slot), inputCount: inputCount) {
                config.routing[uid] = matrix
                markConfigDirty()
            }
        }

        let permission = Permissions.microphone()
        // ---- transport: shared memory whenever the driver offers it
        var sink: Session.Sink?
        if let version, version.supportsSharedMemory, let generation = version.shmGeneration {
            if sharedRing?.generation != generation {
                releaseSharedRing()
                sharedRing = SharedRing()
            }
            if let ring = sharedRing, ring.generation == generation {
                sink = .shared(generation: generation)
            }
        } else if sharedRing != nil {
            releaseSharedRing()
        }
        if sink == nil, let feederID {
            sink = .feeder(feederID, bufferFrames: config.feederBufferFrames)
        }

        // ---- monitor output
        let defaultOutputID = try? HAL.get(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioObjectID(0))
        let defaultOutput = outputs.first { $0.id == defaultOutputID }
        let monitorDevice = config.monitorDeviceUID.flatMap { uid in outputs.first { $0.uid == uid } }
            ?? (config.monitorDeviceUID == nil ? defaultOutput : nil)
        var monitorTarget: MonitorTarget?
        if !config.monitoredSlots.isEmpty, let dev = monitorDevice {
            let channel = config.monitorChannelOffset < dev.outputChannels ? config.monitorChannelOffset : 0
            monitorTarget = MonitorTarget(device: dev.id, channel: channel, rate: dev.nominalRate)
        }

        let demand = config.alwaysOn || anyMicInUse || (metersVisible && config.liveMetersWhenIdle)
            || monitorTarget != nil
        let canRun = driver.isUsable && sink != nil && sourceDevice != nil
            && permission == .authorized && !asleep

        var desired: Session?
        if canRun, let sink, let sourceDevice {
            desired = Session(
                sourceID: sourceDevice.id, rate: sourceDevice.nominalRate,
                channels: sourceDevice.inputChannels, sink: sink)
        }

        // ---- drive the engine
        let now = DispatchTime.now()
        switch phase {
        case .running, .cooldown:
            guard let desired else {
                stopEngine()
                phase = .stopped
                break
            }
            if desired != session {
                stopEngine()
                startEngine(desired)
            } else if demand {
                phase = .running
                cooldownUntil = nil
            } else {
                if phase == .running {
                    phase = .cooldown
                    cooldownUntil = now + Self.cooldown
                }
                if let until = cooldownUntil, now >= until {
                    stopEngine()
                    phase = .stopped
                } else if let until = cooldownUntil {
                    scheduleAt(until)
                }
            }
        case .stopped, .failed:
            guard demand, let desired else {
                if case .failed = phase, !demand { phase = .stopped }
                break
            }
            if let retryAt, now < retryAt {
                scheduleAt(retryAt)
            } else {
                startEngine(desired)
            }
        }

        // ---- monitor: attached/detached without touching capture
        if monitorTarget != appliedMonitor {
            do {
                try engine.setMonitor(device: monitorTarget?.device, channel: monitorTarget?.channel ?? 0)
                appliedMonitor = monitorTarget
            } catch {
                lastError = String(localized: "Couldn't start monitoring: \(userFacingDetail(error))")
                appliedMonitor = monitorTarget // don't retry in a loop; device events re-evaluate
            }
        }

        // ---- listeners for everything that can change these facts
        var keys: Set<ListenerSet.Key> = [
            .init(HAL.system, kAudioHardwarePropertyDevices),
            .init(HAL.system, kAudioHardwarePropertyPlugInList),
            .init(HAL.system, kAudioHardwarePropertyServiceRestarted),
            .init(HAL.system, kAudioHardwarePropertyDefaultOutputDevice),
        ]
        if let dev = monitorDevice, monitorTarget != nil {
            keys.insert(.init(dev.id, kAudioDevicePropertyDeviceIsAlive))
            keys.insert(.init(dev.id, kAudioDevicePropertyNominalSampleRate))
        }
        if let plugin {
            keys.insert(.init(plugin, AudioObjectPropertySelector(DAF_PROP_CONFIG)))
        }
        if let feederID {
            keys.insert(.init(feederID, kAudioDevicePropertyDeviceIsAlive))
        }
        for mic in mics {
            if let id = mic.deviceID {
                keys.insert(.init(id, kAudioDevicePropertyDeviceIsRunningSomewhere))
                keys.insert(.init(id, kAudioDevicePropertyDeviceIsAlive))
            }
        }
        if let src = sourceDevice {
            keys.insert(.init(src.id, kAudioDevicePropertyDeviceIsAlive))
            keys.insert(.init(src.id, kAudioDevicePropertyNominalSampleRate))
            keys.insert(.init(src.id, kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput))
        }
        listeners?.update(to: keys)

        // ---- publish
        var sourceState: SourceState?
        if let uid = sourceUID {
            if let dev = sourceDevice {
                let names = channelNameCache[dev.id] ?? AudioDevice.inputChannelNames(dev.id, count: inputCount)
                channelNameCache[dev.id] = names
                if config.sourceName != dev.name {
                    config.sourceName = dev.name
                    markConfigDirty()
                }
                sourceState = SourceState(
                    uid: uid, name: dev.name, connected: true, channelNames: names, sampleRate: dev.nominalRate)
            } else {
                sourceState = SourceState(
                    uid: uid, name: config.sourceName ?? uid, connected: false, channelNames: [], sampleRate: 0)
            }
        }

        var s = CoordinatorState()
        s.outputs = outputs
        s.defaultOutputName = defaultOutput?.name
        s.monitor = MonitorState(
            deviceName: monitorDevice?.name, outputChannels: monitorDevice?.outputChannels ?? 0,
            active: engine.isMonitoring)
        if case .shared? = session?.sink {
            s.transport = .sharedMemory
        } else if session != nil {
            s.transport = .feeder
        }
        s.driver = driver
        s.driverInstalled = driverInstalled
        s.mics = mics
        s.sources = sources
        s.source = sourceState
        s.permission = permission
        s.phase = phase
        s.config = config
        s.routing = config.matrix(for: sourceUID)
        s.lastError = lastError
        s.asleep = asleep
        lastState = s
        onState?(s)
    }

    /// Re-sends the last state with the current config (after a routing edit).
    private func publish() {
        guard var s = lastState else { return }
        s.config = config
        s.routing = config.matrix(for: config.sourceUID)
        s.lastError = lastError
        s.phase = phase
        s.monitor.active = engine.isMonitoring
        lastState = s
        onState?(s)
    }

    private func pushParams() {
        let matrix = config.matrix(for: config.sourceUID)
        let params = ParamsBuilder.build(
            matrix: matrix, activeSlots: Set(micSlots.map(\.slot)), inputCount: inputCount,
            monitoredSlots: Set(config.monitoredSlots), monitorGainDB: config.monitorGainDB)
        engine.publish(params)
    }

    private func startEngine(_ desired: Session) {
        pushParams()
        do {
            switch desired.sink {
            case .shared:
                guard let ring = sharedRing else { throw HALError(kAudioHardwareNotRunningError, "shared ring") }
                try engine.startPush(source: desired.sourceID, ring: ring)
            case let .feeder(feederID, bufferFrames):
                try engine.start(source: desired.sourceID, feeder: feederID, feederBufferFrames: bufferFrames)
            }
            session = desired
            phase = .running
            cooldownUntil = nil
            retryAt = nil
            failures = 0
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep],
                    reason: "Routing audio to the virtual microphones")
            }
        } catch {
            session = nil
            failures += 1
            let delay = Self.backoff[min(failures - 1, Self.backoff.count - 1)]
            let nextRetry = DispatchTime.now() + delay
            retryAt = nextRetry
            phase = .failed(String(localized: "Couldn't start audio: \(userFacingDetail(error))"))
            scheduleAt(nextRetry)
        }
    }

    private func stopEngine() {
        engine.stop()
        session = nil
        cooldownUntil = nil
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }
}
