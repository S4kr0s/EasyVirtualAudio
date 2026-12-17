import DAFCore
import EasyKit
import SwiftUI

struct MenuPopoverView: View {
    @Environment(AppModel.self) private var model
    let maxBodyHeight: CGFloat?, openRouting: () -> Void, openSettings: () -> Void

    var body: some View {
        Panel("EasyVirtualAudio",
              status: StatusChip(model.problem == nil ? model.statusText : String(localized: "Needs attention"), state: model.chipState),
              open: openRouting, settings: openSettings, quit: { NSApp.terminate(nil) },
              hostBacked: true, maxBodyHeight: maxBodyHeight) {
            if let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String { Text(verbatim: v) } // l10n: version number
        } content: {
            if let problem = model.problem {
                Text(problem).font(EasyTokens.label) // l10n: AppModel.problem: String(localized:)
                HStack {
                    if case .ok = model.state.driver {} else {
                        Button(model.installing ? String(localized: "Installing…") : driverButtonTitle) { model.installDriver() }.disabled(model.installing) // l10n: driverButtonTitle: String(localized:)
                    }
                    switch model.state.permission {
                    case .notDetermined: Button("Allow microphone access") { model.requestMicrophone() }
                    case .denied, .restricted: Button("Open privacy settings") { model.openPrivacySettings() }
                    case .authorized: EmptyView()
                    }
                }.controlSize(.small)
            }
            if let error = model.state.lastError {
                HStack(alignment: .top) {
                    Text(error).font(.caption).foregroundStyle(EasyTokens.danger) // l10n: state.lastError: String(localized:)
                    Spacer()
                    Button("Dismiss error", systemImage: "xmark.circle.fill") { model.coordinator.clearError() }.labelStyle(.iconOnly).buttonStyle(.plain)
                }
            }
            Tile(String(localized: "Audio interface"), leading: { EmptyView() }) { sourceSection }
            Tile(String(localized: "Virtual mics"), leading: { EmptyView() }) { micsSection }
        }
    }

    private var driverButtonTitle: String { if case .missing = model.state.driver { return String(localized: "Install driver…") }; return String(localized: "Update driver…") }

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Interface", selection: Binding.of({ model.state.source?.uid ?? "" }, { model.coordinator.setSource(uid: $0) })) {
                if model.state.source == nil { Text("Choose…").tag("") }
                ForEach(model.state.sources) { d in Text(verbatim: "\(d.name) (\(formatInputCount(d.inputChannels)))").tag(d.uid) }
                if let s = model.state.source, !s.connected { Text("\(s.name) (disconnected)").tag(s.uid) }
            }.pickerStyle(.menu).labelsHidden()
            if let names = model.state.source?.channelNames, !names.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 20, maximum: 28))], alignment: .leading, spacing: 6) {
                    ForEach(Array(names.enumerated()), id: \.offset) { i, name in
                        VStack(spacing: 3) {
                            SegmentedMeter(decibels: model.inputLevelDB(i), peakDB: model.inputPeakHoldDB(i)).accessibilityLabel(name) // l10n: user data
                            Text("\(i + 1)").font(.caption2).foregroundStyle(EasyTokens.inkSecondary)
                        }.help(name) // l10n: user data
                    }
                }
            }
        }
    }

    private var micsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.state.mics.isEmpty {
                // l10n: both branches String(localized:)
                Text(model.state.driver.isUsable ? String(localized: "No virtual mics yet.") : String(localized: "Install the driver to create virtual mics."))
                    .font(.caption).foregroundStyle(EasyTokens.inkSecondary)
            }
            ForEach(model.state.mics) { mic in
                let master = model.state.routing.master(slot: mic.slot)
                HStack(spacing: 8) {
                    Circle().fill(mic.inUse ? EasyTokens.live : EasyTokens.ledOff).frame(width: 8, height: 8)
                        .help(mic.inUse ? String(localized: "In use") : String(localized: "Not in use")) // l10n: both branches String(localized:)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(mic.name).lineLimit(1) // l10n: user data
                        if mic.inUse, let c = mic.clients.first { Text(AppModel.appName(bundleID: c)).font(.caption2).foregroundStyle(EasyTokens.inkSecondary) } // l10n: user data
                    }
                    Spacer()
                    VStack(spacing: 2) {
                        BarMeter(decibels: model.micLevelDB(slot: mic.slot, side: 0)).frame(width: 58).accessibilityLabel("Left level")
                        BarMeter(decibels: model.micLevelDB(slot: mic.slot, side: 1)).frame(width: 58).accessibilityLabel("Right level")
                    }
                    MonitorToggle(slot: mic.slot)
                    MuteToggle(slot: mic.slot, muted: master.muted, activeIcon: "speaker.wave.2.fill", fixedWidth: 18)
                }
            }
            Button("Add mic", systemImage: "plus") { model.coordinator.addMic() }.controlSize(.small)
                .disabled(!model.state.driver.isUsable || model.state.mics.count >= DriverClient.maxSlots)
        }
    }
}
