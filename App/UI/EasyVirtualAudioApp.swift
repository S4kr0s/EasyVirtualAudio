import AppKit
import DAFCore
import EasyKit
import EasyUpdater
import OSLog
import SwiftUI

@main
struct EasyVirtualAudioApp: App {
    @NSApplicationDelegateAdaptor(StatusItemController.self) private var statusItem
    @Environment(\.openWindow) private var openWindow

    init() {
        do { try LegacyMigration.run(oldDomain: AppIdentity.legacyPreferencesDomain, newDomain: AppIdentity.bundleID, marker: AppIdentity.migrationMarker) }
        catch { Logger(subsystem: AppIdentity.bundleID, category: "LegacyMigration").error("Could not migrate preferences: \(error.localizedDescription, privacy: .public)") }
    }

    var body: some Scene {
        let _ = statusItem.openWindow = openWindow
        Window(String(localized: "EasyVirtualAudio Routing"), id: "routing") {
            RoutingWindow().appWindow(minWidth: 560, minHeight: 360)
        }.defaultLaunchBehavior(.suppressed).windowToolbarStyle(.unified).defaultSize(width: 760, height: 520)
        Window(String(localized: "EasyVirtualAudio Settings"), id: "settings") {
            SettingsView().appWindow(minWidth: 480, minHeight: 420)
        }.defaultLaunchBehavior(.suppressed).windowToolbarStyle(.unified).defaultSize(width: 540, height: 610)
    }
}

private extension View {
    func appWindow(minWidth: CGFloat, minHeight: CGFloat) -> some View {
        environment(AppModel.shared).environment(\.locale, MetricFormat.appLocale)
            .frame(minWidth: minWidth, minHeight: minHeight).toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    }
}

@MainActor
enum AppInfo {
    static let updater = AppUpdater()
    static var about: AboutInfo {
        AboutInfo(license: "GPL-3.0", repository: URL(string: "https://github.com/S4kr0s/EasyVirtualAudio") ?? URL(filePath: "/"),
                  disclaimer: String(localized: "Not affiliated with Discord or Steinberg."), diagnosticsFields: { diagnosticsFields })
    }
    static func showAbout() { AboutWindow.show(about); NSApp.activate() }
    static var diagnosticsFields: [DiagnosticsField] {
        let s = AppModel.shared.state
        let drv = switch s.driver { case .missing: "missing"; case let .incompatible(v): "incompatible (\(v))"; case let .outdated(v): "outdated (\(v))"; case let .ok(v): "ok (\(v))" }
        let src = if let src = s.source { if src.connected { "connected (\(src.channelNames.count) ch)" } else { "disconnected" } } else { "none" }
        return [
            DiagnosticsField("Driver", drv), DiagnosticsField("Microphone access", "\(s.permission)"), DiagnosticsField("Interface", src),
            DiagnosticsField("Capture", "\(s.phase)"), DiagnosticsField("Transport", s.transport.map { "\($0)" } ?? "none"),
            DiagnosticsField("Virtual mics", "\(s.mics.count), \(s.mics.filter(\.inUse).count) in use"), DiagnosticsField("Monitoring", String(describing: s.monitor.active)),
        ]
    }
}

@MainActor
private final class StatusItemController: NSObject, NSApplicationDelegate {
    var openWindow: OpenWindowAction?
    private var item: NSStatusItem?
    private lazy var panel = FloatingPanelController { [unowned self] in
        let h = item?.button?.window?.screen?.visibleFrame.height
        return AnyView(MenuPopoverView(maxBodyHeight: h.map { max(0, $0 - 150) },
                                       openRouting: { self.open("routing") }, openSettings: { self.open("settings") })
            .environment(AppModel.shared).environment(\.locale, MetricFormat.appLocale))
    }
    func applicationDidFinishLaunching(_ n: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength); self.item = item
        item.button?.target = self; item.button?.action = #selector(togglePanel); item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        panel.onClose = { AppModel.shared.surface("panel", visible: false) }; panel.onSettings = { [weak self] in self?.open("settings") }
        updateSymbol()
        Task { @MainActor in try? await Task.sleep(for: .seconds(3)); _ = AppInfo.updater }
    }
    func applicationWillTerminate(_ n: Notification) { AppModel.shared.coordinator.flush() }
    private func updateSymbol() {
        let sym = withObservationTracking { AppModel.shared.statusSymbol } onChange: { [weak self] in Task { @MainActor in self?.updateSymbol() } }
        let img = NSImage(systemSymbolName: sym, accessibilityDescription: "EasyVirtualAudio"); img?.isTemplate = true; item?.button?.image = img
    }
    private lazy var contextMenu: NSMenu = {
        let m = NSMenu()
        m.addItem(AboutWindow.menuItem { AppInfo.about }); m.addItem(AppInfo.updater.makeMenuItem())
        m.addItem(Diagnostics.menuItem(fields: { AppInfo.diagnosticsFields })); m.addItem(.separator())
        let s = NSMenuItem(title: String(localized: "Settings…"), action: #selector(openSettings), keyEquivalent: ","); s.target = self; m.addItem(s)
        m.addItem(NSMenuItem(title: String(localized: "Quit EasyVirtualAudio"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return m
    }()
    @objc private func openSettings() { open("settings") }
    @objc private func togglePanel() {
        guard let btn = item?.button else { return }
        if let e = NSApp.currentEvent, e.type == .rightMouseUp || e.modifierFlags.contains(.control) {
            panel.close(); item?.menu = contextMenu; btn.performClick(nil); item?.menu = nil; return
        }
        panel.toggle(relativeTo: btn)
        if panel.isShown { AppModel.shared.surface("panel", visible: true) }
    }
    private func open(_ id: String) { panel.close(); openWindow?(id: id); NSApp.activate() }
}
