import DAFCore
import EasyKit
import EasyUpdater
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: EasyTokens.space3) {
                DashboardCard(String(localized: "General"), systemImage: "gearshape") {
                    Toggle("Launch at login", isOn: Binding(
                        get: { model.loginItem == .enabled },
                        set: { model.setLoginItem($0) }))
                    if model.loginItem == .requiresApproval {
                        Text("Approve EasyVirtualAudio in System Settings → General → Login Items.")
                            .font(.caption).foregroundStyle(EasyTokens.inkSecondary)
                    }
                    Toggle("Keep capturing even when no app uses a virtual mic", isOn: Binding(
                        get: { model.state.config.alwaysOn },
                        set: { model.coordinator.setAlwaysOn($0) }))
                    Toggle("Live meters while this window or the menu is open", isOn: Binding(
                        get: { model.state.config.liveMetersWhenIdle },
                        set: { model.coordinator.setLiveMetersWhenIdle($0) }))
                    if model.state.transport == .feeder {
                        Picker("Buffer size", selection: Binding(
                            get: { model.state.config.feederBufferFrames },
                            set: { model.coordinator.setFeederBufferFrames($0) }
                        )) {
                            ForEach(AppConfig.feederBufferChoices, id: \.self) { frames in
                                Text("\(frames) frames (\(decimal(Double(frames) / 48.0)) ms)").tag(frames)
                            }
                        }
                    }
                }

                DashboardCard(String(localized: "Monitoring"), systemImage: "headphones") {
                    Picker("Output", selection: Binding(
                        get: { model.state.config.monitorDeviceUID ?? "" },
                        set: { model.coordinator.setMonitorDevice(uid: $0.isEmpty ? nil : $0) }
                    )) {
                        Text("System default (\(model.state.defaultOutputName ?? String(localized: "none")))").tag("")
                        ForEach(model.state.outputs) { device in
                            Text(verbatim: "\(device.name) (\(formatOutputCount(device.outputChannels)))").tag(device.uid)
                        }
                    }
                    if model.state.monitor.outputChannels > 2 {
                        Picker("Channels", selection: Binding(
                            get: { model.state.config.monitorChannelOffset },
                            set: { model.coordinator.setMonitorChannelOffset($0) }
                        )) {
                            ForEach(Array(stride(from: 0, to: model.state.monitor.outputChannels - 1, by: 2)), id: \.self) { first in
                                Text("\(first + 1)–\(first + 2)").tag(first)
                            }
                        }
                    }
                    HStack {
                        Text("Volume")
                        Slider(value: Binding(
                            get: { model.state.config.monitorGainDB },
                            set: { model.coordinator.setMonitorGain(dB: $0) }
                        ), in: -40...12)
                        // l10n: formatDB: number
                        Text(formatDB(model.state.config.monitorGainDB))
                            .font(EasyTokens.label.monospacedDigit())
                            .foregroundStyle(model.state.config.monitorGainDB > 0 ? EasyTokens.warn : EasyTokens.inkSecondary)
                            .frame(width: 62, alignment: .trailing)
                    }
                    // l10n: monitorSummary: String(localized:)
                    Text(monitorSummary).font(.caption).foregroundStyle(EasyTokens.inkSecondary)
                    Text("Turn monitoring on per mic with the headphones button. Use headphones: monitoring a mic through speakers feeds back. Monitored audio is real playback, so a whole-screen share in Discord includes it.")
                        .font(.caption).foregroundStyle(EasyTokens.inkSecondary)
                }

                DashboardCard(String(localized: "Driver"), systemImage: "cpu") {
                    // l10n: driverStatus returns String(localized:)
                    LabeledContent("Status", value: driverStatus)
                    if let embedded = DriverInstaller.embeddedBuildID {
                        // l10n: build ID from the bundled driver, not language text
                        LabeledContent("Bundled build", value: embedded)
                    }
                    Text("Installing asks for your administrator password and restarts the macOS audio service, so sound in every app drops for a moment.")
                        .font(.caption).foregroundStyle(EasyTokens.inkSecondary)
                    if let error = model.lastInstallError {
                        // l10n: AppModel.lastInstallError: localized InstallerError or userFacingDetail
                        Text(error).font(.caption).foregroundStyle(EasyTokens.danger)
                    }
                } trailing: {
                    HStack {
                        // l10n: installTitle: String(localized:)
                        Button(model.installing ? String(localized: "Working…") : installTitle) { model.installDriver() }
                            .disabled(model.installing || DriverInstaller.embeddedURL == nil)
                        Button("Uninstall…", role: .destructive) { model.confirmUninstall = true }
                            .disabled(model.installing || !model.state.driverInstalled)
                    }
                    .controlSize(.small)
                }

                DashboardCard(String(localized: "Updates"), systemImage: "arrow.triangle.2.circlepath") {
                    UpdateSettings(AppInfo.updater)
                    HStack(spacing: EasyTokens.space2) {
                        Button("About EasyVirtualAudio") { AppInfo.showAbout() }
                        CopyDiagnosticsButton(fields: { AppInfo.diagnosticsFields })
                    }
                    .controlSize(.small)
                }

                DashboardCard(String(localized: "Diagnostics"), systemImage: "waveform.path.ecg") {
                    let s = model.stats
                    // l10n: phaseText returns String(localized:)
                    LabeledContent("Capture", value: phaseText)
                    if let transport = model.state.transport {
                        // l10n: transport text is String(localized:) in both branches
                        LabeledContent("Transport", value: transport == .sharedMemory
                            ? String(localized: "Shared memory (not visible to screen capture)")
                            : String(localized: "Feeder device (fallback — heard by whole-screen shares)"))
                    }
                    if model.isLive {
                        // l10n: clock text is String(localized:) in both branches
                        LabeledContent("Clock correction", value: s.locked != 0
                            ? String(localized: "\(decimal(s.ratio_ppm, signed: true)) ppm (locked)")
                            : String(localized: "\(decimal(s.ratio_ppm, signed: true)) ppm"))
                        LabeledContent("Buffer latency", value: String(localized: "\(decimal(s.latency_frames / 48.0)) ms (error \(decimal(s.latency_error, signed: true)) frames)"))
                        LabeledContent("Resyncs / underruns / overruns / stalls",
                                       value: "\(s.resyncs) / \(s.underruns) / \(s.overruns) / \(s.stalls)")
                    }
                    if model.state.monitor.active {
                        let m = model.monitorStats
                        LabeledContent("Monitor", value: String(localized: "\(decimal(m.latency_frames / 48.0)) ms, \(decimal(m.ratio_ppm, signed: true)) ppm, \(Int(clamping: m.resyncs)) resyncs"))
                    }
                    if let runtime = model.driverRuntime {
                        let gaps = runtime.mics.reduce(Int64(0)) { $0 + $1.gapFramesWhileFeeding }
                        LabeledContent("Driver gaps while feeding", value: String(localized: "\(gaps) frames"))
                    }
                    Toggle("Replace input 1 with a 997 Hz test tone", isOn: Binding(
                        get: { model.testToneOn }, set: { model.testToneOn = $0 }))
                }
            }
            .padding(EasyTokens.space4)
        }
        .toggleStyle(.checkbox)
        .foregroundStyle(EasyTokens.ink)
        .monospacedDigit()
        .background(EasyTokens.surfaceWindow.ignoresSafeArea())
        .background(VisibilityObserver { model.surface("settings", visible: $0) })
        .onAppear { model.refreshLoginItem() }
        .confirmationDialog("Uninstall the driver?", isPresented: Binding(
            get: { model.confirmUninstall }, set: { model.confirmUninstall = $0 })) {
            Button("Uninstall", role: .destructive) { model.installDriver(uninstall: true) }
        } message: {
            Text("The virtual mics disappear from all apps. Audio restarts briefly.")
        }
    }

    // EasyKit has no unit for sub-second latency, frame counts or clock correction.
    private func decimal(_ value: Double, signed: Bool = false) -> String {
        value.formatted(.number.locale(MetricFormat.appLocale)
            .precision(.fractionLength(1)).sign(strategy: signed ? .always() : .automatic))
    }

    private var monitorSummary: String {
        let names = model.state.mics.filter { model.isMonitored($0.slot) }.map(\.name)
        if names.isEmpty { return String(localized: "No mic is being monitored.") }
        let list = names.formatted(.list(type: .and).locale(MetricFormat.appLocale))
        guard let target = model.state.monitor.deviceName else {
            return String(localized: "Monitoring \(list), but no output device is available.")
        }
        return model.state.monitor.active
            ? String(localized: "Monitoring \(list) on \(target).")
            : String(localized: "Monitoring \(list) on \(target) (starts with capture).")
    }

    private var installTitle: String {
        switch model.state.driver {
        case .missing: return String(localized: "Install driver…")
        case .ok: return String(localized: "Reinstall driver…")
        default: return String(localized: "Update driver…")
        }
    }

    private var driverStatus: String {
        switch model.state.driver {
        case .missing: return String(localized: "Not installed")
        case let .incompatible(v): return String(localized: "Incompatible (\(v))")
        case let .outdated(v): return String(localized: "Installed \(v) — an update is bundled")
        case let .ok(v): return String(localized: "Installed \(v)")
        }
    }

    private var phaseText: String {
        switch model.state.phase {
        case .stopped: return String(localized: "Stopped (waiting for an app to use a virtual mic)")
        case .running: return String(localized: "Running")
        case .cooldown: return String(localized: "Running (stopping soon)")
        case let .failed(m): return m
        }
    }
}
