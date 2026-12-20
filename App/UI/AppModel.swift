import AppKit
import DAFCore
import DAFEngine
import EasyKit
import Foundation
import Observation

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()
    struct CellKey: Hashable { var input, slot: Int }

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

    init() { coordinator.start { [weak self] s in Task { @MainActor in self?.apply(s) } } }

    private func apply(_ s: CoordinatorState) {
        if s != state { state = s }
        let ch = s.source?.channelNames.count ?? 0
        if inputDB.count != ch {
            inputDB = Array(repeating: -60, count: ch); inputPeakDB = Array(repeating: -60, count: ch)
            inputPeakHoldTicks = Array(repeating: 0, count: ch); rawInputPeaks = Array(repeating: 0, count: ch)
        }
        if s.permission == .notDetermined && !micPromptRequested { micPromptRequested = true; requestMicrophone() }
        let d = UserDefaults.standard
        guard s.driver.isUsable, !s.mics.isEmpty, !d.bool(forKey: FirstMicLocalizer.markerKey) else { return }
        guard let r = FirstMicLocalizer.rename(mics: s.mics.map { MicSlotConfig(slot: $0.slot, name: $0.name) }, alreadyDone: false)
        else { d.set(true, forKey: FirstMicLocalizer.markerKey); return }
        if !firstMicRenameSent { firstMicRenameSent = true; coordinator.renameMic(slot: r.slot, to: r.name) }
    }

    var isLive: Bool { state.phase == .running || state.phase == .cooldown }

    var problem: String? {
        if case .missing = state.driver { return String(localized: "The virtual mic driver isn't installed.") }
        if case .incompatible = state.driver { return String(localized: "The installed driver is incompatible with this app — update it.") }
        if state.permission == .denied || state.permission == .restricted { return String(localized: "Microphone access is off for EasyVirtualAudio.") }
        if state.permission == .notDetermined { return String(localized: "EasyVirtualAudio needs microphone access to read your interface.") }
        if let src = state.source, !src.connected { return String(localized: "\(src.name) is not connected.") }
        if state.source == nil { return String(localized: "Choose the interface to read from.") }
        if case let .failed(msg) = state.phase { return msg }
        if isLive && stats.zero_input_blocks > 300 {
            return state.source.map { String(localized: "Receiving digital silence from \($0.name).") }
                ?? String(localized: "Receiving digital silence from the interface.")
        }
        return nil
    }

    var statusText: String {
        if let problem { return problem }
        let users = state.mics.filter(\.inUse)
        if let first = users.first {
            let app = first.clients.first.map(Self.appName(bundleID:)) ?? String(localized: "an app")
            return users.count == 1 ? String(localized: "Live — \(first.name) in use by \(app)") : String(localized: "Live — \(users.count) mics in use")
        }
        if isLive && state.monitor.active {
            return state.monitor.deviceName.map { String(localized: "Live — monitoring on \($0)") } ?? String(localized: "Live — monitoring")
        }
        if isLive { return String(localized: "Live") }
        return state.mics.isEmpty ? String(localized: "No virtual mics") : String(localized: "Idle — waiting for an app")
    }

    var chipState: StatusChip.State {
        if case .failed = state.phase { return .danger }
        return problem != nil ? .warning : (isLive || state.anyMicInUse ? .live : .neutral)
    }
    var statusSymbol: String { problem != nil ? "exclamationmark.triangle" : (state.anyMicInUse ? "waveform.circle.fill" : "waveform.circle") }

    static func appName(bundleID: String) -> String {
        if let c = appNameCache[bundleID] { return c }
        let n = if bundleID.lowercased().contains("discord") { "Discord" }
        else if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: "")
        } else { bundleID }
        if appNameCache.count >= 64 { appNameCache.removeAll(keepingCapacity: true) }
        appNameCache[bundleID] = n; return n
    }

    func inputLevelDB(_ ch: Int) -> Double { inputDB.indices.contains(ch) ? inputDB[ch] : -60 }
    func inputPeakHoldDB(_ ch: Int) -> Double { inputPeakDB.indices.contains(ch) ? inputPeakDB[ch] : -60 }
    func micLevelDB(slot: Int, side: Int) -> Double { let i = slot * 2 + side; return micDB.indices.contains(i) ? micDB[i] : -60 }
    func isMonitored(_ slot: Int) -> Bool { state.config.monitoredSlots.contains(slot) }
    func requestMicrophone() { Task { _ = await Permissions.requestMicrophone(); coordinator.refresh() } }
    func openPrivacySettings() { if let u = Permissions.privacySettingsURL { NSWorkspace.shared.open(u) } }
    func refreshLoginItem() { loginItem = LoginItem.state }
    func updateRouting(_ change: (inout RoutingMatrix) -> Void) { var m = state.routing; change(&m); state.routing = m; coordinator.updateRouting(m) }
    func setMuted(slot: Int, _ muted: Bool) { updateRouting { var m = $0.master(slot: slot); m.muted = muted; $0.setMaster(m) } }
    func setLoginItem(_ on: Bool) { do { try LoginItem.set(enabled: on) } catch { NSLog("login item: \(error)") }; loginItem = LoginItem.state }

    func installDriver(uninstall: Bool = false) {
        guard !installing else { return }; installing = true
        Task.detached { [coordinator] in
            var msg: String?
            do { if uninstall { try DriverInstaller.uninstall() } else { try DriverInstaller.install() } }
            catch DriverInstaller.InstallerError.cancelled {}
            catch let e as DriverInstaller.InstallerError { msg = e.localizedMessage(bundle: .main) }
            catch { msg = userFacingDetail(error) }
            await MainActor.run { self.installing = false; if let msg { self.lastInstallError = msg } }
            coordinator.refresh()
        }
    }

    func surface(_ id: String, visible: Bool) {
        if visible { visibleSurfaces.insert(id) } else {
            visibleSurfaces.remove(id)
            if id == "settings" { driverRuntime = nil }
            if id == "routing" { editingCell = nil; nameDrafts.removeAll() }
        }
        coordinator.setMetersVisible(!visibleSurfaces.isEmpty)
        if visibleSurfaces.isEmpty {
            meterTask?.cancel(); meterTask = nil
            if inputDB.contains(where: { $0 > -60 }) { inputDB = Array(repeating: -60, count: inputDB.count) }
            if inputPeakDB.contains(where: { $0 > -60 }) { inputPeakDB = Array(repeating: -60, count: inputPeakDB.count) }
            for i in inputPeakHoldTicks.indices { inputPeakHoldTicks[i] = 0 }
            if micDB.contains(where: { $0 > -60 }) { micDB = Array(repeating: -60, count: micDB.count) }
        } else if meterTask == nil {
            coordinator.refresh()
            meterTask = Task { [weak self] in
                var tick = 0
                while !Task.isCancelled { self?.pollMeters(slow: tick % 15 == 0); tick += 1; try? await Task.sleep(for: .milliseconds(33)) }
            }
        } else if visible && id == "settings" { refreshDiagnostics() }
    }

    private func pollMeters(slow: Bool) {
        if visibleSurfaces.contains("panel") || visibleSurfaces.contains("routing") {
            coordinator.engine.readMeters(inputs: &rawInputPeaks, mics: &rawMicPeaks)
            updateLevels(&inputDB, raw: rawInputPeaks, peakHold: true)
            updateLevels(&micDB, raw: rawMicPeaks, peakHold: false)
        }
        if slow { refreshDiagnostics() }
    }

    private func updateLevels(_ levels: inout [Double], raw: [Float], peakHold: Bool) {
        var next = levels, changed = false, nextPeak = peakHold ? inputPeakDB : [], peakChanged = false
        for i in next.indices {
            let db = raw[i] > 0 ? max(-60, min(0, 20 * log10(Double(raw[i])))) : -60, u = max(db, next[i] - 6)
            if abs(u - next[i]) >= 0.05 { next[i] = u; changed = true }
            if peakHold {
                let cur = nextPeak[i], held: Double
                if u >= cur { held = u; inputPeakHoldTicks[i] = 45 }
                else if inputPeakHoldTicks[i] > 0 { inputPeakHoldTicks[i] -= 1; held = cur }
                else { held = max(u, cur - 0.66) }
                if abs(held - cur) >= 0.05 { nextPeak[i] = held; peakChanged = true }
            }
        }
        if changed { levels = next }; if peakChanged { inputPeakDB = nextPeak }
    }

    private func refreshDiagnostics() {
        let e = coordinator.engine, open = visibleSurfaces.contains("settings")
        if open || isLive { stats = e.stats() }
        if open { if state.monitor.active { monitorStats = e.monitorStats() }; driverRuntime = DriverClient.pluginID().flatMap(DriverClient.status(plugin:)) }
    }
}
