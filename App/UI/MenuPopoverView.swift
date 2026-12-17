import DAFCore
import EasyKit
import SwiftUI

struct MenuPopoverView: View {
    @Environment(AppModel.self) private var model
    let maxBodyHeight: CGFloat?
    let openRouting: () -> Void
    let openSettings: () -> Void

    var body: some View {
        Panel("EasyVirtualAudio",
              status: StatusChip(model.problem == nil ? model.statusText : String(localized: "Needs attention"), state: model.chipState),
              open: openRouting, settings: openSettings, quit: { NSApp.terminate(nil) },
              hostBacked: true, maxBodyHeight: maxBodyHeight) {
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                // l10n: version number
                Text(verbatim: version)
            }
        } content: {
            if let problem = model.problem {
                // l10n: AppModel.problem: String(localized:) or CaptureCoordinator status
                Text(problem).font(EasyTokens.label)
                problemActions
            }
            if let error = model.state.lastError {
                errorBanner(error)
            }
            Tile(String(localized: "Audio interface"), leading: { EmptyView() }) {
                sourceSection
            }
            Tile(String(localized: "Virtual mics"), leading: { EmptyView() }) {
                micsSection
            }
        }
    }

    @ViewBuilder
    private var problemActions: some View {
        HStack {
            switch model.state.driver {
            case .missing, .incompatible, .outdated:
                // l10n: driverButtonTitle: String(localized:)
                Button(model.installing ? String(localized: "Installing…") : driverButtonTitle) { model.installDriver() }
                    .disabled(model.installing)
            case .ok:
                EmptyView()
            }
            switch model.state.permission {
            case .notDetermined:
                Button("Allow microphone access") { model.requestMicrophone() }
            case .denied, .restricted:
                Button("Open privacy settings") { model.openPrivacySettings() }
            case .authorized:
                EmptyView()
            }
        }
        .controlSize(.small)
    }

    private var driverButtonTitle: String {
        if case .missing = model.state.driver { return String(localized: "Install driver…") }
        return String(localized: "Update driver…")
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top) {
            // l10n: state.lastError from CaptureCoordinator: String(localized:)
            Text(message).font(.caption).foregroundStyle(EasyTokens.danger)
            Spacer()
            Button("Dismiss error", systemImage: "xmark.circle.fill") { model.coordinator.clearError() }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
        }
    }

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Interface", selection: Binding(
                get: { model.state.source?.uid ?? "" },
                set: { model.coordinator.setSource(uid: $0) }
            )) {
                if model.state.source == nil {
                    Text("Choose…").tag("")
                }
                ForEach(model.state.sources) { device in
                    Text(verbatim: "\(device.name) (\(formatInputCount(device.inputChannels)))").tag(device.uid)
                }
                if let source = model.state.source, !source.connected {
                    Text("\(source.name) (disconnected)").tag(source.uid)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()

            if let names = model.state.source?.channelNames, !names.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 20, maximum: 28))], alignment: .leading, spacing: 6) {
                    ForEach(Array(names.enumerated()), id: \.offset) { index, name in
                        VStack(spacing: 3) {
                            SegmentedMeter(decibels: model.inputLevelDB(index), peakDB: model.inputPeakHoldDB(index))
                                // l10n: user data (channel name from the interface)
                                .accessibilityLabel(name)
                            Text("\(index + 1)").font(.caption2).foregroundStyle(EasyTokens.inkSecondary)
                        }
                        // l10n: user data (channel name from the interface)
                        .help(name)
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
                MicRow(mic: mic)
            }
            Button("Add mic", systemImage: "plus") { model.coordinator.addMic() }
                .controlSize(.small)
                .disabled(!model.state.driver.isUsable || model.state.mics.count >= DriverClient.maxSlots)
        }
    }
}

private struct MicRow: View {
    @Environment(AppModel.self) private var model
    let mic: MicSlotState

    var body: some View {
        let master = model.state.routing.master(slot: mic.slot)
        HStack(spacing: 8) {
            Circle()
                .fill(mic.inUse ? EasyTokens.live : EasyTokens.ledOff)
                .frame(width: 8, height: 8)
                // l10n: both branches String(localized:)
                .help(mic.inUse ? String(localized: "In use") : String(localized: "Not in use"))
            VStack(alignment: .leading, spacing: 1) {
                // l10n: user data (mic name)
                Text(mic.name).lineLimit(1)
                if mic.inUse, let client = mic.clients.first {
                    // l10n: user data (app name from the system)
                    Text(AppModel.appName(bundleID: client)).font(.caption2).foregroundStyle(EasyTokens.inkSecondary)
                }
            }
            Spacer()
            VStack(spacing: 2) {
                BarMeter(decibels: model.micLevelDB(slot: mic.slot, side: 0)).frame(width: 58)
                    .accessibilityLabel("Left level")
                BarMeter(decibels: model.micLevelDB(slot: mic.slot, side: 1)).frame(width: 58)
                    .accessibilityLabel("Right level")
            }
            MonitorToggle(slot: mic.slot)
            Button {
                model.setMuted(slot: mic.slot, !master.muted)
            } label: {
                Image(systemName: master.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .foregroundStyle(master.muted ? EasyTokens.warn : EasyTokens.ink)
                    .frame(width: 18)
            }
            .buttonStyle(.borderless)
            // l10n: both branches String(localized:)
            .help(master.muted ? String(localized: "Unmute") : String(localized: "Mute"))
        }
    }
}
