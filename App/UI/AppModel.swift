import AppKit
import DAFCore
import DAFEngine
import EasyKit
import Foundation
import Observation

/// Main-actor view model: mirrors the coordinator's state and polls meters only while UI is visible.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    struct CellKey: Hashable { var input: Int; var slot: Int }
    var editingCell: CellKey?
    var nameDrafts: [Int: String] = [:]
    var confirmRemoveSlot: Int?
    var confirmUninstall = false
    var lastInstallError: String?
    var testToneOn = false { didSet { coordinator.setTestTone(channel: testToneOn ? 0 : nil) } }

    private(set) var state = CoordinatorState()
    private(set) var inputDB: [Double] = []
    private(set) var inputPeakDB: [Double] = []
    private(set) var micDB: [Double] = Array(repeating: -60, count: 16)
    private(set) var stats = daf_engine_stats()
    private(set) var monitorStats = daf_engine_stats()
    private(set) var driverRuntime: DriverRuntimeStatus?
    private(set) var installing = false
    private(set) var loginItem: LoginItem.State = .disabled

    let coordinator = CaptureCoordinator()
    @ObservationIgnored private var visibleSurfaces: Set<String> = []
    @ObservationIgnored private var firstMicRenameSent = false
    @ObservationIgnored private var micPromptRequested = false
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var rawInputPeaks: [Float] = []
    @ObservationIgnored private var rawMicPeaks: [Float] = Array(repeating: 0, count: Int(DAF_OUT_CHANNELS))
    @ObservationIgnored private var inputPeakHoldTicks: [Int] = []
    @ObservationIgnored private static var appNameCache: [String: String] = [:]

    init() {
        coordinator.start { [weak self] newState in
            Task { @MainActor in self?.apply(newState) }
        }
    }

    private func apply(_ newState: CoordinatorState) {
        if newState != state { state = newState }
        let channels = newState.source?.channelNames.count ?? 0
        if inputDB.count != channels {
            inputDB = Array(repeating: -60, count: channels)
            inputPeakDB = Array(repeating: -60, count: channels)
            inputPeakHoldTicks = Array(repeating: 0, count: channels)
            rawInputPeaks = Array(repeating: 0, count: channels)
        }
        if newState.permission == .notDetermined && !micPromptRequested {
            micPromptRequested = true
            requestMicrophone()
        }
        localizeFirstMicOnce(newState)
    }

    private func localizeFirstMicOnce(_ newState: CoordinatorState) {
        let defaults = UserDefaults.standard
        guard newState.driver.isUsable, !newState.mics.isEmpty,
              !defaults.bool(forKey: FirstMicLocalizer.markerKey) else { return }
        let mics = newState.mics.map { MicSlotConfig(slot: $0.slot, name: $0.name) }
        guard let rename = FirstMicLocalizer.rename(mics: mics, alreadyDone: false) else {
            defaults.set(true, forKey: FirstMicLocalizer.markerKey)
            return
        }
        guard !firstMicRenameSent else { return }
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
        problem != nil ? "exclamationmark.triangle" : (state.anyMicInUse ? "waveform.circle.fill" : "waveform.circle")
    }

    static func appName(bundleID: String) -> String {
        if let cached = appNameCache[bundleID] { return cached }
        let resolved: String
        if bundleID.lowercased().contains("discord") {
            resolved = "Discord"
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            resolved = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        } else {
            resolved = bundleID
        }
        if appNameCache.count >= 64 { appNameCache.removeAll(keepingCapacity: true) }
        appNameCache[bundleID] = resolved
        return resolved
    }

    func inputLevelDB(_ channel: Int) -> Double { inputDB.indices.contains(channel) ? inputDB[channel] : -60 }
    func inputPeakHoldDB(_ channel: Int) -> Double { inputPeakDB.indices.contains(channel) ? inputPeakDB[channel] : -60 }
    func micLevelDB(slot: Int, side: Int) -> Double {
        let index = slot * 2 + side
        return micDB.indices.contains(index) ? micDB[index] : -60
    }
    func isMonitored(_ slot: Int) -> Bool { state.config.monitoredSlots.contains(slot) }

    // MARK: - Intents

    func requestMicrophone() {
        Task { _ = await Permissions.requestMicrophone(); coordinator.refresh() }
    }

    func openPrivacySettings() {
        if let url = Permissions.privacySettingsURL { NSWorkspace.shared.open(url) }
    }

    func updateRouting(_ change: (inout RoutingMatrix) -> Void) {
        var matrix = state.routing
        change(&matrix)
        state.routing = matrix
        coordinator.updateRouting(matrix)
    }

    func setMuted(slot: Int, _ muted: Bool) {
        updateRouting { m in var master = m.master(slot: slot); master.muted = muted; m.setMaster(master) }
    }

    func setLoginItem(_ enabled: Bool) {
        do { try LoginItem.set(enabled: enabled) } catch { NSLog("login item: \(error)") }
        loginItem = LoginItem.state
    }

    func refreshLoginItem() { loginItem = LoginItem.state }

    func installDriver(uninstall: Bool = false) {
        guard !installing else { return }
        installing = true
        Task.detached { [coordinator] in
            var message: String?
            do {
                if uninstall { try DriverInstaller.uninstall() } else { try DriverInstaller.install() }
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

    // MARK: - Meters (only while some UI is visible)

    func surface(_ id: String, visible: Bool) {
        if visible {
            visibleSurfaces.insert(id)
        } else {
            visibleSurfaces.remove(id)
            if id == "settings" { driverRuntime = nil }
            if id == "routing" { editingCell = nil; nameDrafts.removeAll() }
        }
        coordinator.setMetersVisible(!visibleSurfaces.isEmpty)
        if visibleSurfaces.isEmpty {
            meterTask?.cancel()
            meterTask = nil
            if inputDB.contains(where: { $0 > -60 }) { inputDB = Array(repeating: -60, count: inputDB.count) }
            if inputPeakDB.contains(where: { $0 > -60 }) { inputPeakDB = Array(repeating: -60, count: inputPeakDB.count) }
            for i in inputPeakHoldTicks.indices { inputPeakHoldTicks[i] = 0 }
            if micDB.contains(where: { $0 > -60 }) { micDB = Array(repeating: -60, count: micDB.count) }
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
        } else if visible && id == "settings" {
            refreshDiagnostics()
        }
    }

    private func pollMeters(slow: Bool) {
        if visibleSurfaces.contains("panel") || visibleSurfaces.contains("routing") {
            coordinator.engine.readMeters(inputs: &rawInputPeaks, mics: &rawMicPeaks)
            updateLevels(&inputDB, raw: rawInputPeaks, updatePeakHold: true)
            updateLevels(&micDB, raw: rawMicPeaks, updatePeakHold: false)
        }
        if slow { refreshDiagnostics() }
    }

    private func updateLevels(_ levels: inout [Double], raw: [Float], updatePeakHold: Bool) {
        var next = levels, changed = false
        var nextPeak = updatePeakHold ? inputPeakDB : [], peakChanged = false
        for i in next.indices {
            let db = raw[i] > 0 ? max(-60, min(0, 20 * log10(Double(raw[i])))) : -60
            let updated = max(db, next[i] - 6)
            if abs(updated - next[i]) >= 0.05 { next[i] = updated; changed = true }
            if updatePeakHold {
                let cur = nextPeak[i], held: Double
                if updated >= cur { held = updated; inputPeakHoldTicks[i] = 45 }
                else if inputPeakHoldTicks[i] > 0 { inputPeakHoldTicks[i] -= 1; held = cur }
                else { held = max(updated, cur - 0.66) }
                if abs(held - cur) >= 0.05 { nextPeak[i] = held; peakChanged = true }
            }
        }
        if changed { levels = next }
        if peakChanged { inputPeakDB = nextPeak }
    }

    private func refreshDiagnostics() {
        let engine = coordinator.engine
        let settingsOpen = visibleSurfaces.contains("settings")
        if settingsOpen || isLive { stats = engine.stats() }
        if settingsOpen {
            if state.monitor.active { monitorStats = engine.monitorStats() }
            driverRuntime = DriverClient.pluginID().flatMap { DriverClient.status(plugin: $0) }
        }
    }
}
