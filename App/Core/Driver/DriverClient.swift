import CoreAudio
import DAFShared
import Foundation
import OSLog

public struct MicSlotConfig: Equatable, Sendable, Codable, Hashable {
    public var slot: Int; public var name: String
    public init(slot: Int, name: String) { self.slot = slot; self.name = name }
    public var uid: String { DAF_MIC_UID_PREFIX + String(slot) }
    public static func defaultName(_ slot: Int) -> String { defaultName(slot, bundle: .main) }
    public static func defaultName(_ slot: Int, bundle: Bundle) -> String { String(localized: "Virtual Mic \(slot + 1)", bundle: bundle, comment: "Default name of a new virtual microphone") }
    public static func driverFallbackName(_ slot: Int) -> String { DAF_DEFAULT_MIC_NAME_PREFIX + String(slot + 1) }
}

public struct DriverVersion: Equatable, Sendable {
    public var protocolVersion: Int; public var version, build, transport: String; public var shmGeneration: UInt64?
    public var supportsSharedMemory: Bool { transport == DAF_TRANSPORT_SHM && shmGeneration != nil }
}

public final class SharedRing: @unchecked Sendable {
    private var mapping = daf_shm_mapping()
    public let vring: OpaquePointer; public let generation, anchorHost: UInt64; public let ticksPerFrame: Double
    public init?() {
        var m = daf_shm_mapping()
        guard daf_shm_open(&m) == 0, let h = daf_shm_header_of(&m)?.pointee, let ring = daf_shm_vring(&m) else { daf_shm_unmap(&m); return nil }
        mapping = m; vring = ring; generation = h.generation; anchorHost = h.anchor_host; ticksPerFrame = h.ticks_per_frame
    }
    deinit { daf_shm_unmap(&mapping) }
}

public struct DriverMicStatus: Equatable, Sendable {
    public var slot: Int; public var running: Bool; public var clientBundleIDs: [String]
    public var readFrames, gapFrames, gapFramesWhileFeeding: Int64
}
public struct DriverRuntimeStatus: Equatable, Sendable {
    public var feederRunning: Bool; public var framesWritten: Int64; public var mics: [DriverMicStatus]
}

public enum DriverClient {
    public static let protocolVersion = Int(DAF_PROTOCOL_VERSION), maxSlots = Int(DAF_MAX_SLOTS), maxNameBytes = Int(DAF_MAX_NAME_BYTES)
    public static func pluginID() -> AudioObjectID? { HAL.translate(kAudioHardwarePropertyTranslateBundleIDToPlugIn, DAF_DRIVER_BUNDLE_ID) }
    public static func feederDeviceID() -> AudioObjectID? { HAL.device(uid: DAF_FEEDER_UID) }
    public static func micDeviceID(slot: Int) -> AudioObjectID? { HAL.device(uid: DAF_MIC_UID_PREFIX + String(slot)) }
    private static func dict(_ p: AudioObjectID, _ s: Int) -> [String: Any]? { HAL.getPropertyList(p, AudioObjectPropertySelector(s)) as? [String: Any] }
    private static func num(_ d: [String: Any], _ k: String) -> NSNumber? { d[k] as? NSNumber }

    public static func version(plugin: AudioObjectID) -> DriverVersion? {
        guard let d = dict(plugin, DAF_PROP_VERSION) else { return nil }
        return DriverVersion(protocolVersion: num(d, DAF_KEY_PROTOCOL)?.intValue ?? 0, version: d[DAF_KEY_VERSION] as? String ?? "",
                             build: d[DAF_KEY_BUILD] as? String ?? "", transport: d[DAF_KEY_TRANSPORT] as? String ?? DAF_TRANSPORT_FEEDER,
                             shmGeneration: (d[DAF_KEY_SHM_GENERATION] as? String).flatMap(UInt64.init))
    }

    public static func config(plugin: AudioObjectID) -> [MicSlotConfig] {
        (dict(plugin, DAF_PROP_CONFIG)?[DAF_KEY_MICS] as? [[String: Any]] ?? []).compactMap { e in
            guard let slot = num(e, DAF_KEY_SLOT)?.intValue, let name = e[DAF_KEY_NAME] as? String else { return nil }
            return MicSlotConfig(slot: slot, name: name)
        }.sorted { $0.slot < $1.slot }
    }

    public static func encode(_ mics: [MicSlotConfig]) -> CFDictionary {
        [DAF_KEY_SCHEMA: Int(DAF_CONFIG_SCHEMA), DAF_KEY_MICS: mics.map { [DAF_KEY_SLOT: $0.slot, DAF_KEY_NAME: $0.name] as [String: Any] }] as CFDictionary
    }

    public static func validate(_ mics: [MicSlotConfig]) -> String? {
        if mics.count > maxSlots { return String(localized: "At most \(maxSlots) virtual mics.") }
        if Set(mics.map(\.slot)).count != mics.count { return String(localized: "Duplicate slot.") }
        if Set(mics.map(\.name)).count != mics.count { return String(localized: "Mic names must be unique.") }
        for m in mics {
            if m.slot < 0 || m.slot >= maxSlots { return String(localized: "Invalid slot \(m.slot).") }
            if m.name.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "Mic names can't be empty.") }
            if m.name.utf8.count > maxNameBytes { return String(localized: "“\(m.name)” is too long.") }
        }
        return nil
    }

    public static func setConfig(plugin: AudioObjectID, _ mics: [MicSlotConfig]) throws {
        if let p = validate(mics) { throw HALError(kAudioHardwareIllegalOperationError, "set config", userMessage: p) }
        try HAL.setPropertyList(plugin, AudioObjectPropertySelector(DAF_PROP_CONFIG), encode(mics))
    }

    public static func status(plugin: AudioObjectID) -> DriverRuntimeStatus? {
        guard let d = dict(plugin, DAF_PROP_STATUS) else { return nil }
        let mics = (d[DAF_KEY_MICS] as? [[String: Any]] ?? []).map { m in
            DriverMicStatus(slot: num(m, DAF_KEY_SLOT)?.intValue ?? -1, running: num(m, DAF_KEY_RUNNING)?.boolValue ?? false,
                            clientBundleIDs: (m[DAF_KEY_CLIENTS] as? [[String: Any]] ?? []).compactMap { $0[DAF_KEY_BUNDLE_ID] as? String },
                            readFrames: num(m, DAF_KEY_READ_FRAMES)?.int64Value ?? 0, gapFrames: num(m, DAF_KEY_GAP_FRAMES)?.int64Value ?? 0,
                            gapFramesWhileFeeding: num(m, DAF_KEY_GAP_FRAMES_WHILE_FEEDING)?.int64Value ?? 0)
        }
        return DriverRuntimeStatus(feederRunning: num(d, DAF_KEY_FEEDER_RUNNING)?.boolValue ?? false,
                                   framesWritten: num(d, DAF_KEY_FRAMES_WRITTEN)?.int64Value ?? 0, mics: mics)
    }
}

public enum DriverInstaller {
    public static let halFolder = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL")
    public static let embeddedURL: URL? = {
        let u = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/Drivers/EasyVirtualAudio.driver")
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }()
    public static let embeddedBuildID: String? = embeddedURL.flatMap(buildID(ofDriverAt:))
    public static var isInstalled: Bool { isInstalled(inHALFolder: halFolder) }

    public static func buildID(ofDriverAt url: URL) -> String? {
        guard let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return dict[DAF_INFO_BUILD_ID_KEY] as? String
    }
    static func isInstalled(inHALFolder folder: URL) -> Bool {
        ["EasyVirtualAudio.driver", "DiscordAudioFix.driver"].contains { (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent($0).path)) != nil }
    }
    public static func install() throws {
        guard let d = embeddedURL, let s = Bundle.main.url(forResource: "install-driver", withExtension: "sh") else { throw InstallerError.missingResources }
        try runPrivileged(script: s, arguments: [d.path])
    }
    public static func uninstall() throws {
        guard let s = Bundle.main.url(forResource: "uninstall-driver", withExtension: "sh") else { throw InstallerError.missingResources }
        try runPrivileged(script: s, arguments: [])
    }

    public enum InstallerError: Error, CustomStringConvertible, Equatable {
        case missingResources, cancelled, failed(details: String)
        public var description: String { localizedMessage(bundle: .main) }
        public var details: String? { if case let .failed(d) = self { return d }; return nil }
        public func localizedMessage(bundle: Bundle) -> String {
            switch self {
            case .missingResources: String(localized: "The app is missing the driver or its install script. Download EasyVirtualAudio again.", bundle: bundle)
            case .cancelled: String(localized: "Cancelled.", bundle: bundle)
            case .failed: String(localized: "The driver could not be changed. The previous driver was kept. Details are in Console under de.sakros.EasyVirtualAudio.", bundle: bundle)
            }
        }
        static func from(status: Int32, stderr: String) -> InstallerError? {
            guard status != 0 else { return nil }
            return stderr.contains("-128") ? .cancelled : .failed(details: stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static let log = Logger(subsystem: "de.sakros.EasyVirtualAudio", category: "DriverInstaller")
    static func runPrivileged(script: URL, arguments: [String]) throws {
        let q = { (s: String) in "quoted form of \"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let cmd = (["\"/bin/sh\"", q(script.path)] + arguments.map(q)).joined(separator: " & \" \" & ")
        let p = Process(), err = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "do shell script \(cmd) with administrator privileges"]
        p.standardError = err; p.standardOutput = Pipe(); try p.run()
        let stderr = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        if let e = InstallerError.from(status: p.terminationStatus, stderr: stderr) {
            if let d = e.details { log.error("\(script.lastPathComponent, privacy: .public) failed: \(d, privacy: .public)") }
            throw e
        }
    }
}
