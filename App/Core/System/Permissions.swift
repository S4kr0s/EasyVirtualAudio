import AppKit
import AVFoundation
import Foundation
import ServiceManagement

public enum MicPermission: String, Sendable { case authorized, denied, notDetermined, restricted }
public enum Permissions {
    public static func microphone() -> MicPermission {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .authorized; case .denied: .denied; case .restricted: .restricted; case .notDetermined: .notDetermined; @unknown default: .denied
        }
    }
    public static func requestMicrophone() async -> Bool { await AVCaptureDevice.requestAccess(for: .audio) }
    public static let privacySettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
}

public enum LoginItem {
    public enum State: Sendable { case enabled, disabled, requiresApproval, unavailable }
    public static var state: State {
        switch SMAppService.mainApp.status {
        case .enabled: .enabled; case .notRegistered: .disabled; case .requiresApproval: .requiresApproval; default: .unavailable
        }
    }
    public static func set(enabled: Bool) throws { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
}

public final class PowerEvents: @unchecked Sendable {
    private let observers: [NSObjectProtocol]
    public init(onChange: @escaping @Sendable (_ asleep: Bool) -> Void) {
        let c = NSWorkspace.shared.notificationCenter
        observers = [
            c.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in onChange(true) },
            c.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in onChange(false) },
        ]
    }
    deinit { observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver) }
}
