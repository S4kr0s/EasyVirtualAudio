import AppKit
import DAFCore
import DAFEngine
import EasyKit
import Foundation
import Observation

/// Main-actor view model: mirrors the coordinator's state and polls meters while visible.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    // Ephemeral editor state.
    struct CellKey: Hashable { var input: Int; var slot: Int }
    var editingCell: CellKey?
    var nameDrafts: [Int: String] = [:]
    var confirmRemoveSlot: Int?
    var confirmUninstall = false

    private(set) var state = CoordinatorState()
    private(set) var inputDB: [Double] = []
    private(set) var micDB: [Double] = Array(repeating: -60, count: 16)
    private(set) var stats = daf_engine_stats()
    private(set) var monitorStats = daf_engine_stats()
    private(set) var driverRuntime: DriverRuntimeStatus?
    private(set) var installing = false
    private(set) var loginItem = LoginItem.state
    var testToneOn = false {
        didSet { coordinator.setTestTone(channel: testToneOn ? 0 : nil) }
    }

    let coordinator = CaptureCoordinator()
    @ObservationIgnored private var visibleSurfaces: Set<String> = []
    @ObservationIgnored private var firstMicRenameSent = false
    @ObservationIgnored private var meterTask: Task<Void, Never>?

    init() {
        coordinator.start { [weak self] newState in
            Task { @MainActor in self?.apply(newState) }
        }
        if Permissions.microphone() == .notDetermined {
            requestMicrophone()
        }
    }

    private func apply(_ newState: CoordinatorState) {
        if newState != state {
            state = newState
        }
        if inputDB.count != newState.source?.channelNames.count ?? 0 {
            inputDB = Array(repeating: -60, count: newState.source?.channelNames.count ?? 0)
        }
        localizeFirstMicOnce(newState)
    }

    /// Gives a fresh driver's English "Virtual Mic 1" the app's localized default name, once.
    /// The marker is set only when there is nothing (left) to rename, i.e. after the driver
    /// reports the new name; a rename the driver dropped is tried again on the next launch.
    private func localizeFirstMicOnce(_ newState: CoordinatorState) {
        let defaults = UserDefaults.standard
        guard newState.driver.isUsable, !newState.mics.isEmpty,
              !defaults.bool(forKey: FirstMicLocalizer.markerKey) else { return }
        let mics = newState.mics.map { MicSlotConfig(slot: $0.slot, name: $0.name) }
        guard let rename = FirstMicLocalizer.rename(mics: mics, alreadyDone: false) else {
            defaults.set(true, forKey: FirstMicLocalizer.markerKey)
            return
        }
        guard !firstMicRenameSent else { return } // one attempt per launch
        firstMicRenameSent = true
        coordinator.renameMic(slot: rename.slot, to: rename.name)
    }

    // MARK: - Status

    var isLive: Bool { state.phase == .running || state.phase == .cooldown }

    var problem: String? {
        switch state.driver {
        case .missing: return String(localized: "The virtual mic driver isn't installed.")
        case .incompatible: return String(localized: "The installed driver is incompatible with this app — update it.")
        default: break
        }
        switch state.permission {
        case .denied, .restricted: return String(localized: "Microphone access is off for EasyVirtualAudio.")
        case .notDetermined: return String(localized: "EasyVirtualAudio needs microphone access to read your interface.")
        case .authorized: break
        }
        if let source = state.source, !source.connected { return String(localized: "\(source.name) is not connected.") }
        if state.source == nil { return String(localized: "Choose the interface to read from.") }
        if case let .failed(message) = state.phase { return message }
        if isLive && stats.zero_input_blocks > 300 {
            if let name = state.source?.name { return String(localized: "Receiving digital silence from \(name).") }
            return String(localized: "Receiving digital silence from the interface.")
        }
        return nil
    }

    var statusText: String {
        if let problem { return problem }
        let users = state.mics.filter(\.inUse)
        if let first = users.first {
            let app = first.clients.first.map(Self.appName(bundleID:)) ?? String(localized: "an app")
            return users.count == 1
                ? String(localized: "Live — \(first.name) in use by \(app)")
                : String(localized: "Live — \(users.count) mics in use")
        }
        if isLive && state.monitor.active {
            if let device = state.monitor.deviceName { return String(localized: "Live — monitoring on \(device)") }
            return String(localized: "Live — monitoring")
        }
        if isLive { return String(localized: "Live") }
        return state.mics.isEmpty ? String(localized: "No virtual mics") : String(localized: "Idle — waiting for an app")
    }

    var chipState: StatusChip.State {
        if case .failed = state.phase { return .danger }
        if problem != nil { return .warning }
        return isLive || state.anyMicInUse ? .live : .neutral
    }

    var statusSymbol: String {
        if problem != nil { return "exclamationmark.triangle" }
        return state.anyMicInUse ? "waveform.circle.fill" : "waveform.circle"
    }

    static func appName(bundleID: String) -> String {
        if bundleID.lowercased().contains("discord") { return "Discord" }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleID
    }

    func inputLevelDB(_ channel: Int) -> Double {
        inputDB.indices.contains(channel) ? inputDB[channel] : -60
    }

    func micLevelDB(slot: Int, side: Int) -> Double {
        let index = slot * 2 + side
        return micDB.indices.contains(index) ? micDB[index] : -60
    }

    // MARK: - Intents

    func requestMicrophone() {
        Task {
            _ = await Permissions.requestMicrophone()
            coordinator.refresh()
        }
    }

    func openPrivacySettings() {
        NSWorkspace.shared.open(Permissions.privacySettingsURL)
    }

    func selectSource(_ uid: String) { coordinator.setSource(uid: uid) }
    func updateRouting(_ change: (inout RoutingMatrix) -> Void) {
        var matrix = state.routing
        change(&matrix)
        state.routing = matrix // immediate UI feedback; coordinator republishes
        coordinator.updateRouting(matrix)
    }

    func setMuted(slot: Int, _ muted: Bool) {
        updateRouting { m in
            var master = m.master(slot: slot)
            master.muted = muted
            m.setMaster(master)
        }
    }

    func isMonitored(_ slot: Int) -> Bool { state.config.monitoredSlots.contains(slot) }
    func setMonitored(slot: Int, _ on: Bool) { coordinator.setMonitored(slot: slot, on) }
    func setMonitorDevice(uid: String?) { coordinator.setMonitorDevice(uid: uid) }
    func setMonitorChannel(_ offset: Int) { coordinator.setMonitorChannelOffset(offset) }
    func setMonitorGain(dB: Double) { coordinator.setMonitorGain(dB: dB) }

    func addMic() { coordinator.addMic() }
    func renameMic(slot: Int, to name: String) { coordinator.renameMic(slot: slot, to: name) }
    func removeMic(slot: Int) { coordinator.removeMic(slot: slot) }
    func setAlwaysOn(_ on: Bool) { coordinator.setAlwaysOn(on) }
    func setLiveMeters(_ on: Bool) { coordinator.setLiveMetersWhenIdle(on) }
    func setFeederBuffer(_ frames: Int) { coordinator.setFeederBufferFrames(frames) }
    func clearError() { coordinator.clearError() }

    func setLoginItem(_ enabled: Bool) {
        do {
            try LoginItem.set(enabled: enabled)
        } catch {
            NSLog("login item: \(error)")
        }
        loginItem = LoginItem.state
    }

    func refreshLoginItem() { loginItem = LoginItem.state }

    func installDriver(uninstall: Bool = false) {
        guard !installing else { return }
        installing = true
        Task.detached { [coordinator] in
            var message: String?
            do {
                if uninstall {
                    try DriverInstaller.uninstall()
                } else {
                    try DriverInstaller.install()
                }
            } catch DriverInstaller.InstallerError.cancelled {
            } catch let error as DriverInstaller.InstallerError {
                message = error.localizedMessage(bundle: .main)
            } catch {
                message = userFacingDetail(error)
            }
            await MainActor.run {
                self.installing = false
                if let message { self.lastInstallError = message }
            }
            coordinator.refresh()
        }
    }

    var lastInstallError: String?

    // MARK: - Meters (only while some UI is visible)

    func surface(_ id: String, visible: Bool) {
        if visible {
            visibleSurfaces.insert(id)
        } else {
            visibleSurfaces.remove(id)
        }
        coordinator.setMetersVisible(!visibleSurfaces.isEmpty)
        if visibleSurfaces.isEmpty {
            meterTask?.cancel()
            meterTask = nil
            inputDB = inputDB.map { _ in -60 }
            micDB = micDB.map { _ in -60 }
        } else if meterTask == nil {
            coordinator.refresh()
            meterTask = Task { [weak self] in
                var tick = 0
                while !Task.isCancelled {
                    self?.pollMeters(slow: tick % 15 == 0)
                    tick += 1
                    try? await Task.sleep(for: .milliseconds(33))
                }
            }
        }
    }

    private func pollMeters(slow: Bool) {
        let engine = coordinator.engine
        let count = inputDB.count
        let (inputs, mics) = engine.readMeters(inputs: count)
        inputDB = zip(inputDB, inputs).map(Self.ballistics)
        micDB = zip(micDB, mics).map(Self.ballistics)
        if slow {
            stats = engine.stats()
            monitorStats = engine.monitorStats()
            driverRuntime = DriverClient.pluginID().flatMap { DriverClient.status(plugin: $0) }
        }
    }

    /// Instant attack, ~300 ms release, in dBFS, matching the meter scale.
    private static func ballistics(current: Double, peak: Float) -> Double {
        let db = peak > 0 ? 20 * log10(Double(peak)) : -60
        let target = max(-60, min(0, db))
        return max(target, current - 6)
    }
}
