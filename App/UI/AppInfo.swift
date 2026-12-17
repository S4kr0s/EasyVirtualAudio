import AppKit
import DAFCore
import EasyKit
import EasyUpdater

/// The app's About, update and diagnostics wiring (EasyKit 1.0).
@MainActor
enum AppInfo {
    /// Sparkle's updater, created at launch and kept for the app's lifetime. It stays off in
    /// builds without SUPublicEDKey (development builds).
    static let updater = AppUpdater()

    static var about: AboutInfo {
        let repo = URL(string: "https://github.com/S4kr0s/EasyVirtualAudio") ?? URL(filePath: "/")
        return AboutInfo(license: "GPL-3.0",
                         repository: repo,
                         disclaimer: String(localized: "Not affiliated with Discord or Steinberg."),
                         diagnosticsFields: { diagnosticsFields })
    }

    static func showAbout() {
        AboutWindow.show(about)
        NSApp.activate()
    }

    /// States and counts only: no device or mic names, which users choose themselves.
    static var diagnosticsFields: [DiagnosticsField] {
        let state = AppModel.shared.state
        let driver = switch state.driver {
        case .missing: "missing"
        case let .incompatible(installed): "incompatible (\(installed))"
        case let .outdated(installed): "outdated (\(installed))"
        case let .ok(version): "ok (\(version))"
        }
        // Support text, kept in English on purpose (like the field labels).
        let source = if let source = state.source {
            if source.connected { "connected (\(source.channelNames.count) ch)" } else { "disconnected" }
        } else { "none" }
        return [
            DiagnosticsField("Driver", driver),
            DiagnosticsField("Microphone access", "\(state.permission)"),
            DiagnosticsField("Interface", source),
            DiagnosticsField("Capture", "\(state.phase)"),
            DiagnosticsField("Transport", state.transport.map { "\($0)" } ?? "none"),
            DiagnosticsField("Virtual mics", "\(state.mics.count), \(state.mics.filter(\.inUse).count) in use"),
            DiagnosticsField("Monitoring", String(describing: state.monitor.active)),
        ]
    }
}
