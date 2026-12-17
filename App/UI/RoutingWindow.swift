import DAFCore
import EasyKit
import SwiftUI

/// Full routing matrix: physical inputs (rows) × virtual mics (columns).
struct RoutingWindow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        DashboardCard(model.state.source?.name ?? String(localized: "No interface selected"), systemImage: "waveform") {
            if let source = model.state.source, source.connected {
                Text("\(formatInputCount(source.channelNames.count)) · \(Int(source.sampleRate)) Hz → virtual mics at \(48_000) Hz")
                    .font(EasyTokens.label).foregroundStyle(EasyTokens.inkSecondary)
            }
            if model.state.mics.isEmpty || (model.state.source?.channelNames.isEmpty ?? true) {
                ContentUnavailableView(
                    // l10n: both branches String(localized:)
                    model.state.mics.isEmpty ? String(localized: "No virtual mics") : String(localized: "Interface not connected"),
                    systemImage: "waveform.badge.mic",
                    // l10n: AppModel.problem or String(localized:)
                    description: Text(model.problem ?? String(localized: "Add a virtual mic to start routing.")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    matrix.padding(4)
                }
            }

            Text("Each cell routes one input into a virtual mic with its own gain and pan. Centre pan sends the input to both channels at full level; Discord mixes stereo to mono, so a hard-panned input arrives 6 dB quieter.")
                .font(.caption).foregroundStyle(EasyTokens.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        } trailing: {
            Button("Add mic", systemImage: "plus") { model.coordinator.addMic() }
                .disabled(!model.state.driver.isUsable || model.state.mics.count >= DriverClient.maxSlots)
        }
        .padding(EasyTokens.space4)
        .foregroundStyle(EasyTokens.ink)
        .background(EasyTokens.surfaceWindow.ignoresSafeArea())
        .background(VisibilityObserver { model.surface("routing", visible: $0) })
    }

    private var matrix: some View {
        let names = model.state.source?.channelNames ?? []
        return Grid(alignment: .center, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                ForEach(model.state.mics) { mic in
                    MicColumnHeader(mic: mic)
                }
            }
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(Array(names.enumerated()), id: \.offset) { input, name in
                GridRow {
                    HStack(spacing: 6) {
                        BarMeter(decibels: model.inputLevelDB(input))
                            .frame(width: 32)
                            // l10n: user data (channel name from the interface)
                            .accessibilityLabel(name)
                        // l10n: user data (channel name from the interface)
                        Text(name).lineLimit(1).frame(minWidth: 90, alignment: .leading)
                    }
                    .gridColumnAlignment(.leading)
                    ForEach(model.state.mics) { mic in
                        RouteCellButton(input: input, inputName: name, mic: mic)
                    }
                }
            }
        }
    }
}

private struct MicColumnHeader: View {
    @Environment(AppModel.self) private var model
    let mic: MicSlotState

    private var name: Binding<String> {
        Binding(
            get: { model.nameDrafts[mic.slot] ?? mic.name },
            set: { model.nameDrafts[mic.slot] = $0 })
    }

    private var confirmRemove: Binding<Bool> {
        Binding(
            get: { model.confirmRemoveSlot == mic.slot },
            set: { if !$0 { model.confirmRemoveSlot = nil } })
    }

    var body: some View {
        let master = model.state.routing.master(slot: mic.slot)
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                Circle().fill(mic.inUse ? EasyTokens.live : EasyTokens.ledOff).frame(width: 7, height: 7)
                TextField("Name", text: name)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 120)
                    .onSubmit { commitName() }
                Button {
                    if mic.inUse { model.confirmRemoveSlot = mic.slot } else { model.coordinator.removeMic(slot: mic.slot) }
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("Remove this virtual mic")
            }
            MixerVolumeSlider(String(localized: "Volume"), volume: Binding(
                get: { master.gainDB <= RoutingMatrix.minGainDB ? 0 : 100 * pow(10, master.gainDB / 20) },
                set: { setGain($0 > 0 ? 20 * log10($0 / 100) : RoutingMatrix.minGainDB) }
            ), levelDB: max(model.micLevelDB(slot: mic.slot, side: 0), model.micLevelDB(slot: mic.slot, side: 1)))
            .frame(width: 164)
            HStack(spacing: 4) {
                // The percentage slider ends at +6 dB. Keep the full master gain range accessible.
                // l10n: formatDB: number
                Stepper(formatDB(master.gainDB), value: Binding(get: { master.gainDB }, set: { setGain($0) }),
                        in: RoutingMatrix.minGainDB...12, step: 0.5)
                    .controlSize(.mini)
                    .font(EasyTokens.label)
                    .foregroundStyle(master.gainDB > 0 ? EasyTokens.warn : EasyTokens.inkSecondary)
                MonitorToggle(slot: mic.slot)
                Button {
                    model.setMuted(slot: mic.slot, !master.muted)
                } label: {
                    Image(systemName: master.muted ? "speaker.slash.fill" : "speaker.wave.2")
                        .foregroundStyle(master.muted ? EasyTokens.warn : EasyTokens.ink)
                }
                .buttonStyle(.borderless)
                // l10n: both branches String(localized:)
                .help(master.muted ? String(localized: "Unmute") : String(localized: "Mute"))
            }
        }
        .onChange(of: mic.name) { _, _ in model.nameDrafts[mic.slot] = nil }
        .confirmationDialog(
            String(localized: "\(mic.name) is in use"), isPresented: confirmRemove
        ) {
            Button("Remove", role: .destructive) { model.coordinator.removeMic(slot: mic.slot) }
        } message: {
            // l10n: String(localized:)
            Text(mic.clients.first.map { String(localized: "\(AppModel.appName(bundleID: $0)) is using this mic. It will lose its input.") }
                 ?? String(localized: "An app is using this mic. It will lose its input."))
        }
    }

    private func commitName() {
        let trimmed = name.wrappedValue.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed == mic.name {
            model.nameDrafts[mic.slot] = nil
        } else {
            model.coordinator.renameMic(slot: mic.slot, to: trimmed)
        }
    }

    private func setGain(_ db: Double) {
        model.updateRouting { routing in
            var master = routing.master(slot: mic.slot)
            master.gainDB = db
            routing.setMaster(master)
        }
    }
}

private struct RouteCellButton: View {
    @Environment(AppModel.self) private var model
    let input: Int
    let inputName: String
    let mic: MicSlotState

    private var editing: Binding<Bool> {
        let key = AppModel.CellKey(input: input, slot: mic.slot)
        return Binding(
            get: { model.editingCell == key },
            set: { model.editingCell = $0 ? key : (model.editingCell == key ? nil : model.editingCell) })
    }

    var body: some View {
        let activeCell = model.state.routing.cell(input: input, slot: mic.slot)
            .flatMap { ($0.enabled && $0.gainDB > RoutingMatrix.minGainDB) ? $0 : nil }
        Button {
            editing.wrappedValue = true
        } label: {
            // l10n: numbers, formatPan: String(localized:)
            Text(activeCell.map { "\(formatDB($0.gainDB)) · \(formatPan($0.pan))" } ?? "—")
                .font(.caption.monospacedDigit())
                .frame(width: 150, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(activeCell != nil ? EasyTokens.surfaceControl : EasyTokens.groove))
        }
        .buttonStyle(.plain)
        .popover(isPresented: editing, arrowEdge: .bottom) {
            CellEditor(input: input, inputName: inputName, mic: mic)
        }
    }
}

private struct CellEditor: View {
    @Environment(AppModel.self) private var model
    let input: Int
    let inputName: String
    let mic: MicSlotState

    private var cell: RouteCell {
        model.state.routing.cell(input: input, slot: mic.slot) ?? RouteCell(input: input, slot: mic.slot, enabled: false)
    }

    private func update(_ change: @escaping (inout RouteCell) -> Void) {
        model.updateRouting { m in
            var c = m.cell(input: input, slot: mic.slot) ?? RouteCell(input: input, slot: mic.slot, enabled: false)
            change(&c)
            m.setCell(c)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Route \(inputName) → \(mic.name)", isOn: Binding(
                get: { cell.enabled },
                set: { on in update { $0.enabled = on } }))
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Text("Gain")
                    Slider(value: Binding(get: { cell.gainDB }, set: { v in update { $0.gainDB = v } }),
                           in: RoutingMatrix.minGainDB...RoutingMatrix.maxGainDB)
                        .frame(width: 180)
                    // l10n: formatDB: number
                    Text(formatDB(cell.gainDB))
                        .font(EasyTokens.label.monospacedDigit())
                        .foregroundStyle(cell.gainDB > 0 ? EasyTokens.warn : EasyTokens.inkSecondary)
                        .frame(width: 62, alignment: .trailing)
                    Button("0 dB") { update { $0.gainDB = 0 } }.controlSize(.small)
                }
                GridRow {
                    Text("Pan")
                    Slider(value: Binding(get: { cell.pan }, set: { v in update { $0.pan = v } }), in: -1...1)
                        .frame(width: 180)
                    // l10n: formatPan: String(localized:)
                    Text(formatPan(cell.pan)).font(.caption.monospacedDigit()).frame(width: 56, alignment: .trailing)
                    Button("Centre") { update { $0.pan = 0 } }.controlSize(.small)
                }
            }
            .disabled(!cell.enabled)
            HStack {
                Spacer()
                Button("Remove route", role: .destructive) {
                    model.updateRouting { $0.removeCell(input: input, slot: mic.slot) }
                }
                .disabled(model.state.routing.cell(input: input, slot: mic.slot) == nil)
            }
        }
        .padding(14)
    }
}
