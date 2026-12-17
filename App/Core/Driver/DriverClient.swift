import CoreAudio
import DAFShared
import Foundation

public struct MicSlotConfig: Equatable, Sendable, Codable, Hashable {
    public var slot: Int
    public var name: String

    public init(slot: Int, name: String) {
        self.slot = slot
        self.name = name
    }

    public var uid: String { DAF_MIC_UID_PREFIX + String(slot) }
    /// Name for a mic the app creates, in the app's language ("Virtuelles Mikro 2").
    public static func defaultName(_ slot: Int) -> String { defaultName(slot, bundle: .main) }
    public static func defaultName(_ slot: Int, bundle: Bundle) -> String {
        String(localized: "Virtual Mic \(slot + 1)", bundle: bundle, comment: "Default name of a new virtual microphone")
    }
    /// The driver's own English name for a fresh driver's mic (it has no user locale).
    public static func driverFallbackName(_ slot: Int) -> String { DAF_DEFAULT_MIC_NAME_PREFIX + String(slot + 1) }
}

public struct DriverVersion: Equatable, Sendable {
    public var protocolVersion: Int
    public var version: String
    public var build: String
    /// "shm": the app writes the driver's shared-memory ring; "feeder": via the hidden device.
    public var transport: String
    public var shmGeneration: UInt64?

    public var supportsSharedMemory: Bool { transport == DAF_TRANSPORT_SHM && shmGeneration != nil }
}

/// The driver's shared-memory loopback ring, mapped into this process. Writing it needs no
/// audio output IOProc, so screen capture (which records what apps play) never sees the mics.
public final class SharedRing: @unchecked Sendable {
    private var mapping = daf_shm_mapping()
    public let vring: OpaquePointer
    public let generation: UInt64
    public let anchorHost: UInt64
    public let ticksPerFrame: Double

    public init?() {
        var m = daf_shm_mapping()
        guard daf_shm_open(&m) == 0,
              let header = daf_shm_header_of(&m)?.pointee,
              let ring = daf_shm_vring(&m)
        else {
            daf_shm_unmap(&m)
            return nil
        }
        mapping = m
        vring = ring
        generation = header.generation
        anchorHost = header.anchor_host
        ticksPerFrame = header.ticks_per_frame
    }

    deinit {
        daf_shm_unmap(&mapping)
    }
}

public struct DriverMicStatus: Equatable, Sendable {
    public var slot: Int
    public var running: Bool
    public var clientBundleIDs: [String]
    public var readFrames: Int64
    public var gapFrames: Int64
    public var gapFramesWhileFeeding: Int64
}

public struct DriverRuntimeStatus: Equatable, Sendable {
    public var feederRunning: Bool
    public var framesWritten: Int64
    public var mics: [DriverMicStatus]
}

/// App side of the driver protocol: custom properties on the plug-in object.
public enum DriverClient {
    public static let protocolVersion = Int(DAF_PROTOCOL_VERSION)
    public static let maxSlots = Int(DAF_MAX_SLOTS)
    public static let maxNameBytes = Int(DAF_MAX_NAME_BYTES)

    public static func pluginID() -> AudioObjectID? {
        HAL.translate(kAudioHardwarePropertyTranslateBundleIDToPlugIn, DAF_DRIVER_BUNDLE_ID)
    }

    public static func feederDeviceID() -> AudioObjectID? {
        HAL.device(uid: DAF_FEEDER_UID)
    }

    public static func micDeviceID(slot: Int) -> AudioObjectID? {
        HAL.device(uid: DAF_MIC_UID_PREFIX + String(slot))
    }

    public static func version(plugin: AudioObjectID) -> DriverVersion? {
        guard let dict = HAL.getPropertyList(plugin, AudioObjectPropertySelector(DAF_PROP_VERSION)) as? [String: Any]
        else { return nil }
        return DriverVersion(
            protocolVersion: (dict[DAF_KEY_PROTOCOL] as? NSNumber)?.intValue ?? 0,
            version: dict[DAF_KEY_VERSION] as? String ?? "",
            build: dict[DAF_KEY_BUILD] as? String ?? "",
            transport: dict[DAF_KEY_TRANSPORT] as? String ?? DAF_TRANSPORT_FEEDER,
            shmGeneration: (dict[DAF_KEY_SHM_GENERATION] as? String).flatMap { UInt64($0) })
    }

    public static func config(plugin: AudioObjectID) -> [MicSlotConfig] {
        guard let dict = HAL.getPropertyList(plugin, AudioObjectPropertySelector(DAF_PROP_CONFIG)) as? [String: Any],
              let mics = dict[DAF_KEY_MICS] as? [[String: Any]]
        else { return [] }
        return mics.compactMap { entry in
            guard let slot = (entry[DAF_KEY_SLOT] as? NSNumber)?.intValue,
                  let name = entry[DAF_KEY_NAME] as? String
            else { return nil }
            return MicSlotConfig(slot: slot, name: name)
        }.sorted { $0.slot < $1.slot }
    }

    public static func encode(_ mics: [MicSlotConfig]) -> CFDictionary {
        let entries: [[String: Any]] = mics.map { [DAF_KEY_SLOT: $0.slot, DAF_KEY_NAME: $0.name] }
        return [DAF_KEY_SCHEMA: Int(DAF_CONFIG_SCHEMA), DAF_KEY_MICS: entries] as CFDictionary
    }

    /// Validates like the driver does, so the UI can explain problems before writing.
    public static func validate(_ mics: [MicSlotConfig]) -> String? {
        if mics.count > maxSlots { return String(localized: "At most \(maxSlots) virtual mics.") }
        if Set(mics.map(\.slot)).count != mics.count { return String(localized: "Duplicate slot.") }
        if Set(mics.map(\.name)).count != mics.count { return String(localized: "Mic names must be unique.") }
        for mic in mics {
            if mic.slot < 0 || mic.slot >= maxSlots { return String(localized: "Invalid slot \(mic.slot).") }
            if mic.name.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "Mic names can't be empty.") }
            if mic.name.utf8.count > maxNameBytes { return String(localized: "“\(mic.name)” is too long.") }
        }
        return nil
    }

    public static func setConfig(plugin: AudioObjectID, _ mics: [MicSlotConfig]) throws {
        if let problem = validate(mics) {
            throw HALError(kAudioHardwareIllegalOperationError, "set config", userMessage: problem)
        }
        try HAL.setPropertyList(plugin, AudioObjectPropertySelector(DAF_PROP_CONFIG), encode(mics))
    }

    public static func status(plugin: AudioObjectID) -> DriverRuntimeStatus? {
        guard let dict = HAL.getPropertyList(plugin, AudioObjectPropertySelector(DAF_PROP_STATUS)) as? [String: Any]
        else { return nil }
        let mics = (dict[DAF_KEY_MICS] as? [[String: Any]] ?? []).map { m in
            DriverMicStatus(
                slot: (m[DAF_KEY_SLOT] as? NSNumber)?.intValue ?? -1,
                running: (m[DAF_KEY_RUNNING] as? NSNumber)?.boolValue ?? false,
                clientBundleIDs: (m[DAF_KEY_CLIENTS] as? [[String: Any]] ?? []).compactMap {
                    $0[DAF_KEY_BUNDLE_ID] as? String
                },
                readFrames: (m[DAF_KEY_READ_FRAMES] as? NSNumber)?.int64Value ?? 0,
                gapFrames: (m[DAF_KEY_GAP_FRAMES] as? NSNumber)?.int64Value ?? 0,
                gapFramesWhileFeeding: (m[DAF_KEY_GAP_FRAMES_WHILE_FEEDING] as? NSNumber)?.int64Value ?? 0)
        }
        return DriverRuntimeStatus(
            feederRunning: (dict[DAF_KEY_FEEDER_RUNNING] as? NSNumber)?.boolValue ?? false,
            framesWritten: (dict[DAF_KEY_FRAMES_WRITTEN] as? NSNumber)?.int64Value ?? 0,
            mics: mics)
    }
}
