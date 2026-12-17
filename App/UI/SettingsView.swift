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
                    Toggle("Launch at login", isOn: Binding.of({ model.loginItem == .enabled }, model.setLoginItem))
                    if model.loginItem == .requiresApproval {
                        Text("Approve EasyVirtualAudio in System Settings → General → Login Items.").font(.caption).foregroundStyle(EasyTokens.inkSecondary)
                    }
                    Toggle("Keep capturing even when no app uses a virtual mic", isOn: Binding.of({ model.state.config.alwaysOn }, model.coordinator.setAlwaysOn))
                    Toggle("Live meters while this window or the menu is open", isOn: Binding.of({ model.state.config.liveMetersWhenIdle }, model.coordinator.setLiveMetersWhenIdle))
                    if model.state.transport == .feeder {
                        Picker("Buffer size", selection: Binding.of({ model.state.config.feederBufferFrames }, model.coordinator.setFeederBufferFrames)) {
                            ForEach(AppConfig.feederBufferChoices, id: \.self) { f in Text("\(f) frames (\(decimal(Double(f) / 48.0)) ms)").tag(f) }
                        }
                    }
                }
                DashboardCard(String(localized: "Monitoring"), systemImage: "headphones") {
                    Picker("Output", selection: Binding.of({ model.state.config.monitorDeviceUID ?? "" }, { model.coordinator.setMonitorDevice(uid: $0.isEmpty ? nil : $0) })) {
                        Text("System default (\(model.state.defaultOutputName ?? String(localized: "none")))").tag("")
                        ForEach(model.state.outputs) { d in Text(verbatim: "\(d.name) (\(formatOutputCount(d.outputChannels)))").tag(d.uid) }
                    }
                    if model.state.monitor.outputChannels > 2 {
                        Picker("Channels", selection: Binding.of({ model.state.config.monitorChannelOffset }, model.coordinator.setMonitorChannelOffset)) {
                            ForEach(Array(stride(from: 0, to: model.state.monitor.outputChannels - 1, by: 2)), id: \.self) { f in Text("\(f + 1)–\(f + 2)").tag(f) }
                        }
                    }
                    HStack {
                        Text("Volume")
                        Slider(value: Binding.of({ model.state.config.monitorGainDB }, model.coordinator.setMonitorGain), in: -40...12)
                        GainReadout(db: model.state.config.monitorGainDB)
                    }
                    Text(monitorSummary).font(.caption).foregroundStyle(EasyTokens.inkSecondary) // l10n: monitorSummary: String(localized:)
                    Text("Turn monitoring on per mic with the headphones button. Use headphones: monitoring a mic through speakers feeds back. Monitored audio is real playback, so a whole-screen share in Discord includes it.")
                        .font(.caption).foregroundStyle(EasyTokens.inkSecondary)
                }
                DashboardCard(String(localized: "Driver"), systemImage: "cpu") {
                    LabeledContent("Status", value: driverStatus) // l10n: driverStatus: String(localized:)
                    if let e = DriverInstaller.embeddedBuildID { LabeledContent("Bundled build", value: e) } // l10n: build ID
                    Text("Installing asks for your administrator password and restarts the macOS audio service, so sound in every app drops for a moment.")
                        .font(.caption).foregroundStyle(EasyTokens.inkSecondary)
                    if let e = model.lastInstallError { Text(e).font(.caption).foregroundStyle(EasyTokens.danger) } // l10n: lastInstallError: localized
                } trailing: {
                    HStack {
                        Button(model.installing ? String(localized: "Working…") : installTitle) { model.installDriver() } // l10n: installTitle: String(localized:)
                            .disabled(model.installing || DriverInstaller.embeddedURL == nil)
                        Button("Uninstall…", role: .destructive) { model.confirmUninstall = true }.disabled(model.installing || !model.state.driverInstalled)
                    }.controlSize(.small)
                }
                DashboardCard(String(localized: "Updates"), systemImage: "arrow.triangle.2.circlepath") {
                    UpdateSettings(AppInfo.updater)
                    HStack(spacing: EasyTokens.space2) {
                        Button("About EasyVirtualAudio") { AppInfo.showAbout() }
                        CopyDiagnosticsButton(fields: { AppInfo.diagnosticsFields })
                    }.controlSize(.small)
                }
                DashboardCard(String(localized: "Diagnostics"), systemImage: "waveform.path.ecg") {
                    let s = model.stats
                    LabeledContent("Capture", value: phaseText) // l10n: phaseText: String(localized:)
                    if let t = model.state.transport {
                        // l10n: both branches String(localized:)
                        LabeledContent("Transport", value: t == .sharedMemory ? String(localized: "Shared memory (not visible to screen capture)") : String(localized: "Feeder device (fallback — heard by whole-screen shares)"))
                    }
                    if model.isLive {
                        // l10n: both branches String(localized:)
                        LabeledContent("Clock correction", value: s.locked != 0 ? String(localized: "\(decimal(s.ratio_ppm, signed: true)) ppm (locked)") : String(localized: "\(decimal(s.ratio_ppm, signed: true)) ppm"))
                        LabeledContent("Buffer latency", value: String(localized: "\(decimal(s.latency_frames / 48.0)) ms (error \(decimal(s.latency_error, signed: true)) frames)"))
                        LabeledContent("Resyncs / underruns / overruns / stalls", value: "\(s.resyncs) / \(s.underruns) / \(s.overruns) / \(s.stalls)")
                    }
                    if model.state.monitor.active {
                        let m = model.monitorStats
                        LabeledContent("Monitor", value: String(localized: "\(decimal(m.latency_frames / 48.0)) ms, \(decimal(m.ratio_ppm, signed: true)) ppm, \(Int(clamping: m.resyncs)) resyncs"))
                    }
                    if let rt = model.driverRuntime {
                        LabeledContent("Driver gaps while feeding", value: String(localized: "\(rt.mics.reduce(Int64(0)) { $0 + $1.gapFramesWhileFeeding }) frames"))
                    }
                    Toggle("Replace input 1 with a 997 Hz test tone", isOn: Binding.of({ model.testToneOn }, { model.testToneOn = $0 }))
                }
            }.padding(EasyTokens.space4)
        }
        .toggleStyle(.checkbox).foregroundStyle(EasyTokens.ink).monospacedDigit()
        .background(EasyTokens.surfaceWindow.ignoresSafeArea())
        .background(VisibilityObserver { model.surface("settings", visible: $0) })
        .onAppear { model.refreshLoginItem() }
        .confirmationDialog("Uninstall the driver?", isPresented: Binding.of({ model.confirmUninstall }, { model.confirmUninstall = $0 })) {
            Button("Uninstall", role: .destructive) { model.installDriver(uninstall: true) }
        } message: { Text("The virtual mics disappear from all apps. Audio restarts briefly.") }
    }

    private func decimal(_ v: Double, signed: Bool = false) -> String {
        v.formatted(.number.locale(MetricFormat.appLocale).precision(.fractionLength(1)).sign(strategy: signed ? .always() : .automatic))
    }
    private var monitorSummary: String {
        let names = model.state.mics.filter { model.isMonitored($0.slot) }.map(\.name)
        if names.isEmpty { return String(localized: "No mic is being monitored.") }
        let list = names.formatted(.list(type: .and).locale(MetricFormat.appLocale))
        guard let tgt = model.state.monitor.deviceName else { return String(localized: "Monitoring \(list), but no output device is available.") }
        return model.state.monitor.active ? String(localized: "Monitoring \(list) on \(tgt).") : String(localized: "Monitoring \(list) on \(tgt) (starts with capture).")
    }
    private var installTitle: String { switch model.state.driver { case .missing: String(localized: "Install driver…"); case .ok: String(localized: "Reinstall driver…"); default: String(localized: "Update driver…") } }
    private var driverStatus: String {
        switch model.state.driver {
        case .missing: String(localized: "Not installed"); case let .incompatible(v): String(localized: "Incompatible (\(v))")
        case let .outdated(v): String(localized: "Installed \(v) — an update is bundled"); case let .ok(v): String(localized: "Installed \(v)")
        }
    }
    private var phaseText: String {
        switch model.state.phase {
        case .stopped: String(localized: "Stopped (waiting for an app to use a virtual mic)"); case .running: String(localized: "Running")
        case .cooldown: String(localized: "Running (stopping soon)"); case let .failed(m): m
        }
    }
}
