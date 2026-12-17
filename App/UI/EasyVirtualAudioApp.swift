import AppKit
import DAFCore
import EasyKit
import OSLog
import SwiftUI

@main
struct EasyVirtualAudioApp: App {
    @NSApplicationDelegateAdaptor(StatusItemController.self) private var statusItem
    @Environment(\.openWindow) private var openWindow

    init() {
        let domain = AppIdentity.bundleID
        do {
            // Preferences and routing only. A login item can't be read from the old bundle ID,
            // so it is not carried over; the CHANGELOG asks users to turn it on again.
            try LegacyMigration.run(oldDomain: AppIdentity.legacyPreferencesDomain, newDomain: domain,
                                    marker: AppIdentity.migrationMarker)
        } catch {
            Logger(subsystem: domain, category: "LegacyMigration")
                .error("Could not migrate preferences: \(error.localizedDescription, privacy: .public)")
        }
    }

    var body: some Scene {
        // The AppKit-hosted panel needs the action from the SwiftUI scene environment.
        let _ = statusItem.openWindow = openWindow
        Window(String(localized: "EasyVirtualAudio Routing"), id: "routing") {
            RoutingWindow()
                .environment(AppModel.shared)
                .environment(\.locale, MetricFormat.appLocale)
                .frame(minWidth: 560, minHeight: 360)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }
        .defaultLaunchBehavior(.suppressed)
        .windowToolbarStyle(.unified)
        .defaultSize(width: 760, height: 520)

        Window(String(localized: "EasyVirtualAudio Settings"), id: "settings") {
            SettingsView()
                .environment(AppModel.shared)
                .environment(\.locale, MetricFormat.appLocale)
                .frame(minWidth: 480, minHeight: 420)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }
        .defaultLaunchBehavior(.suppressed)
        .windowToolbarStyle(.unified)
        .defaultSize(width: 540, height: 610)
    }
}

@MainActor
private final class StatusItemController: NSObject, NSApplicationDelegate {
    var openWindow: OpenWindowAction?
    private var item: NSStatusItem?
    private lazy var panel = FloatingPanelController { [unowned self] in
        let height = item?.button?.window?.screen?.visibleFrame.height
        let content = MenuPopoverView(
            maxBodyHeight: height.map { max(0, $0 - 150) },
            openRouting: { self.open("routing") },
            openSettings: { self.open("settings") }
        )
        .environment(AppModel.shared)
        .environment(\.locale, MetricFormat.appLocale)
        return AnyView(content)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        panel.onClose = { AppModel.shared.surface("panel", visible: false) }
        panel.onSettings = { [weak self] in self?.open("settings") }
        updateSymbol()
        // Defer Sparkle startup off the synchronous launch path; Settings/menu still load it on demand.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            _ = AppInfo.updater
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.coordinator.flush()
    }

    private func updateSymbol() {
        let symbol = withObservationTracking {
            AppModel.shared.statusSymbol
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateSymbol() }
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "EasyVirtualAudio")
        image?.isTemplate = true
        item?.button?.image = image
    }

    /// Right-click (or Control-click) menu: About, updates, diagnostics, Settings, Quit.
    private lazy var contextMenu: NSMenu = {
        let menu = NSMenu()
        menu.addItem(AboutWindow.menuItem { AppInfo.about })
        menu.addItem(AppInfo.updater.makeMenuItem())
        menu.addItem(Diagnostics.menuItem(fields: { AppInfo.diagnosticsFields }))
        menu.addItem(.separator())
        let settings = NSMenuItem(title: String(localized: "Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(NSMenuItem(title: String(localized: "Quit EasyVirtualAudio"),
                                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }()

    @objc private func openSettings() { open("settings") }

    @objc private func togglePanel() {
        guard let button = item?.button else { return }
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            panel.close()
            item?.menu = contextMenu
            button.performClick(nil) // shows the menu under the status item
            item?.menu = nil
            return
        }
        panel.toggle(relativeTo: button)
        if panel.isShown { AppModel.shared.surface("panel", visible: true) }
    }

    private func open(_ id: String) {
        panel.close()
        openWindow?(id: id)
        NSApp.activate()
    }
}
