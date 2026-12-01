import CoreAudio
import Foundation

/// A set of HAL property listeners that can be diffed against a desired set.
/// All methods must be called on `queue`; callbacks are delivered on `queue`.
public final class ListenerSet: @unchecked Sendable {
    public struct Key: Hashable, Sendable {
        public let object: AudioObjectID
        public let selector: AudioObjectPropertySelector
        public let scope: AudioObjectPropertyScope

        public init(
            _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
            _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
        ) {
            self.object = object
            self.selector = selector
            self.scope = scope
        }
    }

    private let queue: DispatchQueue
    private let handler: @Sendable (Key) -> Void
    private var installed: [Key: AudioObjectPropertyListenerBlock] = [:]

    public init(queue: DispatchQueue, handler: @escaping @Sendable (Key) -> Void) {
        self.queue = queue
        self.handler = handler
    }

    public func update(to desired: Set<Key>) {
        for (key, block) in installed where !desired.contains(key) {
            var addr = HAL.address(key.selector, key.scope)
            AudioObjectRemovePropertyListenerBlock(key.object, &addr, queue, block)
            installed[key] = nil
        }
        for key in desired where installed[key] == nil {
            let handler = self.handler
            let block: AudioObjectPropertyListenerBlock = { _, _ in handler(key) }
            var addr = HAL.address(key.selector, key.scope)
            if AudioObjectAddPropertyListenerBlock(key.object, &addr, queue, block) == noErr {
                installed[key] = block
            }
        }
    }

    /// After a coreaudiod restart every object is gone; just forget the registrations.
    public func forgetAll() {
        installed.removeAll()
    }

    public func removeAll() {
        update(to: [])
    }
}
