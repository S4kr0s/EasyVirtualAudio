import CoreAudio
import Foundation

public struct HALError: Error, CustomStringConvertible, Sendable {
    public let status: OSStatus
    public let operation: String
    /// Text already localized for the user (a validation problem), shown instead of the code.
    public let userMessage: String?

    public init(_ status: OSStatus, _ operation: String, userMessage: String? = nil) {
        self.status = status
        self.operation = operation
        self.userMessage = userMessage
    }

    public var description: String { "\(operation) failed (\(fourCC(status)))" }
}

/// The part of an error the status line may show: a HAL error's own localized message or its
/// code, never the English operation name; other errors their system-localized description.
/// The full description goes to the log.
public func userFacingDetail(_ error: Error) -> String {
    NSLog("EasyVirtualAudio error: \(String(describing: error))")
    if let hal = error as? HALError { return hal.userMessage ?? fourCC(hal.status) }
    return (error as NSError).localizedDescription
}

/// Renders an OSStatus as its four-character code when printable, otherwise as a number.
public func fourCC(_ status: OSStatus) -> String {
    let value = UInt32(bitPattern: status)
    let bytes = [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xFF) }
    if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
        return "'" + String(decoding: bytes, as: UTF8.self) + "'"
    }
    return String(status)
}

/// Thin typed access to Core Audio HAL object properties.
public enum HAL {
    public static let system = AudioObjectID(kAudioObjectSystemObject)

    public static func address(
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    public static func has(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> Bool {
        var addr = address(selector, scope, element)
        return AudioObjectHasProperty(object, &addr)
    }

    /// Fixed-size POD value (UInt32, Float64, AudioObjectID, structs).
    public static func get<T>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        initial: T
    ) throws -> T {
        var addr = address(selector, scope, element)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        guard status == noErr else { throw HALError(status, "get \(fourCC(OSStatus(bitPattern: selector)))") }
        return value
    }

    public static func getUInt32(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        try? get(object, selector, scope, initial: UInt32(0))
    }

    public static func getArray<T>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        of: T.Type, zero: T
    ) -> [T] {
        var addr = address(selector, scope)
        var size: UInt32 = 0
        let stride = MemoryLayout<T>.stride
        guard stride > 0, AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr,
              Int(size) >= stride else {
            return []
        }
        var values = [T](repeating: zero, count: Int(size) / stride)
        let status = values.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return kAudioHardwareBadPropertySizeError }
            return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, base)
        }
        guard status == noErr else { return [] }
        return Array(values.prefix(Int(size) / stride))
    }

    public static func objectIDs(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID] {
        getArray(object, selector, scope, of: AudioObjectID.self, zero: 0)
    }

    public static func getString(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> String? {
        var addr = address(selector, scope, element)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let string = value?.takeRetainedValue() else { return nil }
        return string as String
    }

    public static func getPropertyList(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector
    ) -> Any? {
        var addr = address(selector)
        var value: Unmanaged<CFPropertyList>?
        var size = UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let plist = value?.takeRetainedValue() else { return nil }
        return plist
    }

    public static func setPropertyList(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ plist: CFPropertyList
    ) throws {
        var addr = address(selector)
        var ref: CFPropertyList = plist
        let status = withUnsafeMutablePointer(to: &ref) {
            AudioObjectSetPropertyData(
                object, &addr, 0, nil, UInt32(MemoryLayout<CFPropertyList>.size), $0)
        }
        guard status == noErr else { throw HALError(status, "set \(fourCC(OSStatus(bitPattern: selector)))") }
    }

    public static func set<T>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, value: T
    ) throws {
        var addr = address(selector, scope)
        var v = value
        let status = withUnsafeMutablePointer(to: &v) {
            AudioObjectSetPropertyData(object, &addr, 0, nil, UInt32(MemoryLayout<T>.size), $0)
        }
        guard status == noErr else { throw HALError(status, "set \(fourCC(OSStatus(bitPattern: selector)))") }
    }

    /// Looks up an object by a CFString qualifier (UID → device, bundle ID → plug-in).
    public static func translate(_ selector: AudioObjectPropertySelector, _ key: String) -> AudioObjectID? {
        var addr = address(selector)
        var qualifier: CFString = key as CFString
        var result = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &qualifier) { q in
            AudioObjectGetPropertyData(
                system, &addr, UInt32(MemoryLayout<CFString>.size), q, &size, &result)
        }
        guard status == noErr, result != kAudioObjectUnknown else { return nil }
        return result
    }

    public static func device(uid: String) -> AudioObjectID? {
        translate(kAudioHardwarePropertyTranslateUIDToDevice, uid)
    }
}
