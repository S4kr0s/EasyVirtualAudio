import AppKit
import DAFCore
import EasyKit
import SwiftUI

extension Binding {
    @MainActor static func of(_ get: @escaping @MainActor () -> Value, _ set: @escaping @MainActor (Value) -> Void) -> Binding<Value> { Binding(get: get, set: set) }
}

struct VisibilityObserver: NSViewRepresentable {
    var onChange: (Bool) -> Void
    func makeNSView(context: Context) -> ObserverView { let v = ObserverView(); v.onChange = onChange; return v }
    func updateNSView(_ nsView: ObserverView, context: Context) { nsView.onChange = onChange }

    final class ObserverView: NSView {
        var onChange: ((Bool) -> Void)?
        private var observers: [NSObjectProtocol] = [], last: Bool?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow(); observers.forEach(NotificationCenter.default.removeObserver); observers.removeAll()
            guard let window else { return report(false) }
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
                         NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                let closing = name == NSWindow.willCloseNotification
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { if closing { self?.report(false) } else { self?.evaluate() } }
                })
            }
            evaluate()
        }
        private func evaluate() { report(window.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false) }
        private func report(_ v: Bool) { guard v != last else { return }; last = v; onChange?(v) }
        isolated deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
}

private func clampDB(_ db: Double) -> Double { db.isNaN ? -60 : min(max(db, -60), 0) }
private extension View {
    func meterA11y(_ db: Double, _ locale: Locale) -> some View {
        accessibilityElement(children: .ignore).accessibilityValue(MetricFormat.value(db, .decibels, locale: locale)) // l10n: MetricFormat.value
    }
}

struct SegmentedMeter: View {
    let decibels, peakDB: Double
    @Environment(\.locale) private var locale
    private static let thresholds: [Double] = [-54, -48, -42, -36, -30, -24, -18, -12, -6, -4, -2, -1]
    var body: some View {
        let db = clampDB(decibels), held = max(db, clampDB(peakDB))
        Canvas { ctx, _ in
            for i in Self.thresholds.indices {
                let t = Self.thresholds[i], next = i + 1 < Self.thresholds.count ? Self.thresholds[i + 1] : .infinity
                let lit = db >= t || (held >= t && held < next)
                let col: Color = lit ? (t >= -1 ? EasyTokens.danger : (t >= -6 ? EasyTokens.warn : EasyTokens.live)) : EasyTokens.ledOff
                ctx.fill(Path(roundedRect: CGRect(x: 0, y: CGFloat(Self.thresholds.count - 1 - i) * 7, width: 8, height: 5), cornerRadius: 1), with: .color(col))
            }
        }.frame(width: 8, height: 82).meterA11y(db, locale)
    }
}

struct BarMeter: View {
    let decibels: Double
    @Environment(\.locale) private var locale
    var body: some View {
        let db = clampDB(decibels)
        Canvas { ctx, size in
            let cap = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
            ctx.fill(cap, with: .color(EasyTokens.groove))
            guard db > -60 else { return }
            ctx.clip(to: cap)
            var x: CGFloat = 0
            for (lo, hi, col) in [(-60.0, -6.0, EasyTokens.live), (-6.0, -1.0, EasyTokens.warn), (-1.0, 0.0, EasyTokens.danger)] {
                let span = min(db, hi) - lo
                if span > 0 { let w = size.width * CGFloat(span / 60.0); ctx.fill(Path(CGRect(x: x, y: 0, width: w, height: size.height)), with: .color(col)); x += w }
            }
        }.frame(height: 3).meterA11y(db, locale)
    }
}

struct MonitorToggle: View {
    @Environment(AppModel.self) private var model; let slot: Int
    private var monitorHelp: String { model.state.monitor.deviceName.map { String(localized: "Monitor this mic on \($0)") } ?? String(localized: "Monitor this mic on the monitor output") }
    var body: some View {
        let on = model.isMonitored(slot)
        Button { model.coordinator.setMonitored(slot: slot, !on) } label: {
            Image(systemName: on ? "headphones.circle.fill" : "headphones").foregroundStyle(on ? EasyTokens.ink : EasyTokens.inkSecondary).frame(width: 18)
        }.buttonStyle(.borderless).help(on ? String(localized: "Stop monitoring this mic") : monitorHelp) // l10n: monitorHelp: String(localized:)
    }
}

struct MuteToggle: View {
    @Environment(AppModel.self) private var model; let slot: Int, muted: Bool; var activeIcon = "speaker.wave.2", fixedWidth: CGFloat? = nil
    var body: some View {
        Button { model.setMuted(slot: slot, !muted) } label: {
            Image(systemName: muted ? "speaker.slash.fill" : activeIcon).foregroundStyle(muted ? EasyTokens.warn : EasyTokens.ink).frame(width: fixedWidth)
        }.buttonStyle(.borderless).help(muted ? String(localized: "Unmute") : String(localized: "Mute")) // l10n: both branches String(localized:)
    }
}

struct GainReadout: View {
    let db: Double
    var body: some View {
        Text(formatDB(db)).font(EasyTokens.label.monospacedDigit()).foregroundStyle(db > 0 ? EasyTokens.warn : EasyTokens.inkSecondary).frame(width: 62, alignment: .trailing) // l10n: formatDB: number
    }
}

func formatDB(_ db: Double) -> String { if db <= -60 { return "−∞" }; let r = (db * 10).rounded() / 10; return (r > 0 ? "+" : "") + MetricFormat.value(r, .decibels) }
func formatPan(_ pan: Double) -> String {
    if abs(pan) < 0.005 { return String(localized: "C", comment: "Pan position: centre") }
    let pct = MetricFormat.value(abs(pan) * 100, .percent)
    return pan < 0 ? String(localized: "L\(pct)", comment: "Pan position: left, with a percentage") : String(localized: "R\(pct)", comment: "Pan position: right, with a percentage")
}
func formatInputCount(_ count: Int) -> String { String(localized: "\(count) inputs", comment: "Number of audio input channels") }
func formatOutputCount(_ count: Int) -> String { String(localized: "\(count) outputs", comment: "Number of audio output channels") }
