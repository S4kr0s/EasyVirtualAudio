import AppKit
import DAFCore
import EasyKit
import SwiftUI

/// Reports whether the hosting window is actually on screen (menu-bar windows stay alive
/// while hidden, so onAppear/onDisappear aren't reliable for this).
struct VisibilityObserver: NSViewRepresentable {
    var onChange: (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onChange = onChange
    }

    final class ObserverView: NSView {
        var onChange: ((Bool) -> Void)?
        private var observers: [NSObjectProtocol] = []
        private var last: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            guard let window else {
                report(false)
                return
            }
            let center = NotificationCenter.default
            for name in [
                NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
                NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            ] {
                let closing = name == NSWindow.willCloseNotification
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        if closing {
                            self?.report(false)
                        } else {
                            self?.evaluate()
                        }
                    }
                })
            }
            evaluate()
        }

        private func evaluate() {
            guard let window else { return report(false) }
            report(window.isVisible && window.occlusionState.contains(.visible))
        }

        private func report(_ visible: Bool) {
            guard visible != last else { return }
            last = visible
            onChange?(visible)
        }

        isolated deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }
}

/// Single-Canvas 12-LED vertical meter matching EasyKit's segmented style without per-channel
/// TimelineViews or drop-shadow passes.
struct SegmentedMeter: View {
    let decibels: Double
    let peakDB: Double
    @Environment(\.locale) private var locale

    private static let thresholds: [Double] = [-54, -48, -42, -36, -30, -24, -18, -12, -6, -4, -2, -1]

    var body: some View {
        let db = decibels.isNaN ? -60 : min(max(decibels, -60), 0)
        let held = max(db, peakDB.isNaN ? -60 : min(max(peakDB, -60), 0))
        Canvas { context, _ in
            for idx in 0..<Self.thresholds.count {
                let threshold = Self.thresholds[idx]
                let nextThreshold = idx + 1 < Self.thresholds.count ? Self.thresholds[idx + 1] : Double.infinity
                let lit = db >= threshold || (held >= threshold && held < nextThreshold)
                let color: Color = lit
                    ? (threshold >= -1 ? EasyTokens.danger : (threshold >= -6 ? EasyTokens.warn : EasyTokens.live))
                    : EasyTokens.ledOff
                let y = CGFloat(Self.thresholds.count - 1 - idx) * 7
                context.fill(Path(roundedRect: CGRect(x: 0, y: y, width: 8, height: 5), cornerRadius: 1),
                             with: .color(color))
            }
        }
        .frame(width: 8, height: 82)
        .accessibilityElement(children: .ignore)
        // l10n: MetricFormat.value formats a localized decibel value
        .accessibilityValue(MetricFormat.value(db, .decibels, locale: locale))
    }
}

/// Single-Canvas horizontal bar meter matching EasyKit's bar style without GeometryReader/ForEach churn.
struct BarMeter: View {
    let decibels: Double
    @Environment(\.locale) private var locale

    var body: some View {
        let db = decibels.isNaN ? -60 : min(max(decibels, -60), 0)
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            let capsule = Path(roundedRect: rect, cornerRadius: size.height / 2)
            context.fill(capsule, with: .color(EasyTokens.groove))
            guard db > -60 else { return }
            context.clip(to: capsule)
            var x: CGFloat = 0
            for (lower, upper, color) in [(-60.0, -6.0, EasyTokens.live), (-6.0, -1.0, EasyTokens.warn), (-1.0, 0.0, EasyTokens.danger)] {
                let span = min(db, upper) - lower
                if span > 0 {
                    let w = size.width * CGFloat(span / 60.0)
                    context.fill(Path(CGRect(x: x, y: 0, width: w, height: size.height)), with: .color(color))
                    x += w
                }
            }
        }
        .frame(height: 3)
        .accessibilityElement(children: .ignore)
        // l10n: MetricFormat.value formats a localized decibel value
        .accessibilityValue(MetricFormat.value(db, .decibels, locale: locale))
    }
}

/// Headphones toggle: play this mic on the monitor output as well.
struct MonitorToggle: View {
    @Environment(AppModel.self) private var model
    let slot: Int

    var body: some View {
        let on = model.isMonitored(slot)
        Button {
            model.coordinator.setMonitored(slot: slot, !on)
        } label: {
            Image(systemName: on ? "headphones.circle.fill" : "headphones")
                .foregroundStyle(on ? EasyTokens.ink : EasyTokens.inkSecondary)
                .frame(width: 18)
        }
        .buttonStyle(.borderless)
        // l10n: monitorHelp: String(localized:)
        .help(on ? String(localized: "Stop monitoring this mic") : monitorHelp)
    }
}

extension MonitorToggle {
    fileprivate var monitorHelp: String {
        if let device = model.state.monitor.deviceName { return String(localized: "Monitor this mic on \(device)") }
        return String(localized: "Monitor this mic on the monitor output")
    }
}

func formatDB(_ db: Double) -> String {
    if db <= -60 { return "−∞" }
    let rounded = (db * 10).rounded() / 10
    return (rounded > 0 ? "+" : "") + MetricFormat.value(rounded, .decibels)
}

func formatPan(_ pan: Double) -> String {
    if abs(pan) < 0.005 { return String(localized: "C", comment: "Pan position: centre") }
    let percent = MetricFormat.value(abs(pan) * 100, .percent)
    // German keeps L and R too (Links, Rechts); the keys still go through the tables.
    return pan < 0 ? String(localized: "L\(percent)", comment: "Pan position: left, with a percentage")
                   : String(localized: "R\(percent)", comment: "Pan position: right, with a percentage")
}

/// "1 input" / "8 inputs": the plural rules are in Localizable.stringsdict.
func formatInputCount(_ count: Int) -> String {
    String(localized: "\(count) inputs", comment: "Number of audio input channels")
}

func formatOutputCount(_ count: Int) -> String {
    String(localized: "\(count) outputs", comment: "Number of audio output channels")
}
