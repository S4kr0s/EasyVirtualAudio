import CoreAudio
import DAFShared
import Foundation

public struct HALError: Error, CustomStringConvertible, Sendable {
    public let status: OSStatus; public let operation: String; public let userMessage: String?
    public init(_ status: OSStatus, _ operation: String, userMessage: String? = nil) {
        self.status = status; self.operation = operation; self.userMessage = userMessage
    }
    public var description: String { "\(operation) failed (\(fourCC(status)))" }
}

public func userFacingDetail(_ error: Error) -> String {
    NSLog("EasyVirtualAudio error: \(String(describing: error))")
    if let hal = error as? HALError { return hal.userMessage ?? fourCC(hal.status) }
    return (error as NSError).localizedDescription
}

public func fourCC(_ status: OSStatus) -> String {
    let v = UInt32(bitPattern: status), bytes = [24, 16, 8, 0].map { UInt8((v >> UInt32($0)) & 0xFF) }
    return bytes.allSatisfy { $0 >= 0x20 && $0 < 0x7F } ? "'\(String(decoding: bytes, as: UTF8.self))'" : String(status)
}

public enum HAL {
    public static let system = AudioObjectID(kAudioObjectSystemObject)
    public static func address(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                               _ el: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        .init(mSelector: sel, mScope: scope, mElement: el)
    }
    public static func get<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                              _ el: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, initial: T) throws -> T {
        var addr = address(sel, scope, el), val = initial, sz = UInt32(MemoryLayout<T>.size)
        let st = withUnsafeMutablePointer(to: &val) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &sz, $0) }
        guard st == noErr else { throw HALError(st, "get \(fourCC(OSStatus(bitPattern: sel)))") }
        return val
    }
    public static func getUInt32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        try? get(obj, sel, scope, initial: UInt32(0))
    }
    public static func getArray<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, of: T.Type, zero: T) -> [T] {
        var addr = address(sel, scope), sz: UInt32 = 0
        let stride = MemoryLayout<T>.stride
        guard stride > 0, AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &sz) == noErr, Int(sz) >= stride else { return [] }
        var vals = [T](repeating: zero, count: Int(sz) / stride)
        let st = vals.withUnsafeMutableBytes { $0.baseAddress.map { AudioObjectGetPropertyData(obj, &addr, 0, nil, &sz, $0) } ?? kAudioHardwareBadPropertySizeError }
        return st == noErr ? Array(vals.prefix(Int(sz) / stride)) : []
    }
    public static func objectIDs(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        getArray(obj, sel, scope, of: AudioObjectID.self, zero: 0)
    }
    private static func getCF<T: AnyObject>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                                            _ el: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> T? {
        (try? get(obj, sel, scope, el, initial: Optional<Unmanaged<T>>.none))?.takeRetainedValue()
    }
    public static func getString(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                                 _ el: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> String? { (getCF(obj, sel, scope, el) as CFString?) as String? }
    public static func getPropertyList(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> Any? { getCF(obj, sel) as CFPropertyList? }
    public static func setPropertyList(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ plist: CFPropertyList) throws {
        var addr = address(sel), v: CFPropertyList = plist
        let st = withUnsafeMutablePointer(to: &v) { AudioObjectSetPropertyData(obj, &addr, 0, nil, UInt32(MemoryLayout<CFPropertyList>.size), $0) }
        guard st == noErr else { throw HALError(st, "set \(fourCC(OSStatus(bitPattern: sel)))") }
    }
    public static func translate(_ sel: AudioObjectPropertySelector, _ key: String) -> AudioObjectID? {
        var addr = address(sel), q: CFString = key as CFString, res = AudioObjectID(kAudioObjectUnknown), sz = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = withUnsafeMutablePointer(to: &q) { AudioObjectGetPropertyData(system, &addr, UInt32(MemoryLayout<CFString>.size), $0, &sz, &res) }
        return st == noErr && res != kAudioObjectUnknown ? res : nil
    }
    public static func device(uid: String) -> AudioObjectID? { translate(kAudioHardwarePropertyTranslateUIDToDevice, uid) }
}

public struct AudioDevice: Hashable, Sendable, Identifiable {
    public let id: AudioObjectID; public let uid, name: String
    public let inputChannels, outputChannels: Int; public let nominalRate: Double; public let isAlive: Bool
    public var isOurs: Bool { uid.hasPrefix(DAF_MIC_UID_PREFIX) || uid == DAF_FEEDER_UID }

    public static func load(_ id: AudioObjectID) -> AudioDevice? {
        guard let uid = HAL.getString(id, kAudioDevicePropertyDeviceUID) else { return nil }
        return AudioDevice(id: id, uid: uid, name: HAL.getString(id, kAudioObjectPropertyName) ?? uid,
                           inputChannels: channelCount(id, kAudioObjectPropertyScopeInput),
                           outputChannels: channelCount(id, kAudioObjectPropertyScopeOutput),
                           nominalRate: (try? HAL.get(id, kAudioDevicePropertyNominalSampleRate, initial: Float64(0))) ?? 0,
                           isAlive: (HAL.getUInt32(id, kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0)
    }
    public static func channelCount(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        var addr = HAL.address(kAudioDevicePropertyStreamConfiguration, scope), sz: UInt32 = 0
        let minSz = UInt32(MemoryLayout<AudioBufferList>.size)
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &sz) == noErr, sz >= minSz else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(sz), alignment: 16); defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, raw) == noErr, sz >= minSz else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }
    public static func inputChannelNames(_ id: AudioObjectID, count: Int) -> [String] {
        (0..<count).map { i in
            if let n = HAL.getString(id, kAudioObjectPropertyElementName, kAudioObjectPropertyScopeInput, AudioObjectPropertyElement(i + 1)),
               !n.trimmingCharacters(in: .whitespaces).isEmpty { return n }
            return String(localized: "Input \(i + 1)")
        }
    }
    public static func isRunningSomewhere(_ id: AudioObjectID) -> Bool { (HAL.getUInt32(id, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0 }
}

public enum DeviceCatalog {
    public static func devices() -> [AudioDevice] { HAL.objectIDs(HAL.system, kAudioHardwarePropertyDevices).compactMap(AudioDevice.load) }
    public static func sourceCandidates(in all: [AudioDevice]? = nil) -> [AudioDevice] { (all ?? devices()).filter { $0.inputChannels > 0 && !$0.isOurs && $0.isAlive } }
    public static func outputCandidates(in all: [AudioDevice]? = nil) -> [AudioDevice] { (all ?? devices()).filter { $0.outputChannels > 0 && !$0.isOurs && $0.isAlive } }
    public static func preferredSource(in c: [AudioDevice]) -> AudioDevice? { c.max { $0.inputChannels != $1.inputChannels ? $0.inputChannels < $1.inputChannels : $0.name > $1.name } }
}

public final class ListenerSet: @unchecked Sendable {
    public struct Key: Hashable, Sendable {
        public let object: AudioObjectID; public let selector: AudioObjectPropertySelector; public let scope: AudioObjectPropertyScope
        public init(_ o: AudioObjectID, _ s: AudioObjectPropertySelector, _ sc: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) { object = o; selector = s; scope = sc }
    }
    private let queue: DispatchQueue; private let handler: @Sendable (Key) -> Void
    private var installed: [Key: AudioObjectPropertyListenerBlock] = [:]
    public init(queue: DispatchQueue, handler: @escaping @Sendable (Key) -> Void) { self.queue = queue; self.handler = handler }

    public func update(to desired: Set<Key>) {
        for (k, b) in installed where !desired.contains(k) {
            var a = HAL.address(k.selector, k.scope); AudioObjectRemovePropertyListenerBlock(k.object, &a, queue, b); installed[k] = nil
        }
        for k in desired where installed[k] == nil {
            let h = handler; let b: AudioObjectPropertyListenerBlock = { _, _ in h(k) }
            var a = HAL.address(k.selector, k.scope)
            if AudioObjectAddPropertyListenerBlock(k.object, &a, queue, b) == noErr { installed[k] = b }
        }
    }
    public func forgetAll() { installed.removeAll() }
    public func removeAll() { update(to: []) }
}
