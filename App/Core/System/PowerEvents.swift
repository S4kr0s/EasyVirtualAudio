import AppKit
import Foundation

/// Sleep/wake notifications: capture is stopped before sleep and re-evaluated after wake.
public final class PowerEvents: @unchecked Sendable {
    private var observers: [NSObjectProtocol] = []

    public init(onChange: @escaping @Sendable (_ asleep: Bool) -> Void) {
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in
            onChange(true)
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in
            onChange(false)
        })
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach(center.removeObserver)
    }
}
