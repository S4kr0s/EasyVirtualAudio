import DAFShared
import Foundation

public enum AppIdentity {
    public static let bundleID = "de.sakros.EasyVirtualAudio"
    public static let legacyPreferencesDomain = "local.discordaudiofix.app"
    public static let migrationMarker = "EasyKit.migrated"
}

public enum FirstMicLocalizer {
    public static let markerKey = "didLocalizeFirstMic"
    public static func rename(mics: [MicSlotConfig], alreadyDone: Bool, localizedName: (Int) -> String = MicSlotConfig.defaultName) -> MicSlotConfig? {
        guard !alreadyDone, mics.count == 1, let m = mics.first, m.slot == 0, m.name == MicSlotConfig.driverFallbackName(0) else { return nil }
        let n = localizedName(0); return n == m.name ? nil : MicSlotConfig(slot: 0, name: n)
    }
}

public struct RouteCell: Codable, Equatable, Hashable, Sendable {
    public var input, slot: Int; public var enabled: Bool; public var gainDB, pan: Double
    public init(input: Int, slot: Int, enabled: Bool = true, gainDB: Double = 0, pan: Double = 0) {
        self.input = input; self.slot = slot; self.enabled = enabled; self.gainDB = gainDB; self.pan = pan
    }
}

public struct MicMaster: Codable, Equatable, Hashable, Sendable {
    public var slot: Int; public var gainDB: Double; public var muted: Bool
    public init(slot: Int, gainDB: Double = 0, muted: Bool = false) { self.slot = slot; self.gainDB = gainDB; self.muted = muted }
}

public struct RoutingMatrix: Codable, Equatable, Sendable {
    public static let minGainDB = -60.0, maxGainDB = 24.0
    public var cells: [RouteCell] = [], masters: [MicMaster] = [], initializedSlots: [Int] = []
    public init() {}

    public func cell(input: Int, slot: Int) -> RouteCell? { cells.first { $0.input == input && $0.slot == slot } }
    public mutating func setCell(_ cell: RouteCell) {
        var c = cell; c.gainDB = min(max(c.gainDB, Self.minGainDB), Self.maxGainDB); c.pan = min(max(c.pan, -1), 1)
        if let i = cells.firstIndex(where: { $0.input == c.input && $0.slot == c.slot }) { cells[i] = c } else { cells.append(c) }
    }
    public mutating func removeCell(input: Int, slot: Int) { cells.removeAll { $0.input == input && $0.slot == slot } }
    public func master(slot: Int) -> MicMaster { masters.first { $0.slot == slot } ?? MicMaster(slot: slot) }
    public mutating func setMaster(_ master: MicMaster) {
        var m = master; m.gainDB = min(max(m.gainDB, Self.minGainDB), Self.maxGainDB)
        if let i = masters.firstIndex(where: { $0.slot == m.slot }) { masters[i] = m } else { masters.append(m) }
    }
    public mutating func clearSlot(_ slot: Int) {
        cells.removeAll { $0.slot == slot }; masters.removeAll { $0.slot == slot }; initializedSlots.removeAll { $0 == slot }
    }
    @discardableResult
    public mutating func ensureDefaults(slots: [Int], inputCount: Int) -> Bool {
        guard inputCount > 0 else { return false }
        var changed = false
        for s in slots where !initializedSlots.contains(s) {
            if !cells.contains(where: { $0.slot == s }) { cells.append(RouteCell(input: s % inputCount, slot: s)) }
            initializedSlots.append(s); changed = true
        }
        return changed
    }
}

public struct AppConfig: Codable, Equatable, Sendable {
    public static let feederBufferChoices = [128, 256, 512]
    public var schema = 1, sourceUID: String?, sourceName: String?, routing: [String: RoutingMatrix] = [:]
    public var alwaysOn = false, feederBufferFrames = 256, liveMetersWhenIdle = true
    public var monitoredSlots: [Int] = [], monitorDeviceUID: String?, monitorChannelOffset = 0, monitorGainDB = 0.0
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self), d = AppConfig()
        func dec<T: Decodable>(_ k: CodingKeys, _ def: T) throws -> T { try c.decodeIfPresent(T.self, forKey: k) ?? def }
        schema = try dec(.schema, d.schema); sourceUID = try c.decodeIfPresent(String.self, forKey: .sourceUID)
        sourceName = try c.decodeIfPresent(String.self, forKey: .sourceName); routing = try dec(.routing, d.routing)
        alwaysOn = try dec(.alwaysOn, d.alwaysOn); feederBufferFrames = try dec(.feederBufferFrames, d.feederBufferFrames)
        liveMetersWhenIdle = try dec(.liveMetersWhenIdle, d.liveMetersWhenIdle); monitoredSlots = try dec(.monitoredSlots, d.monitoredSlots)
        monitorDeviceUID = try c.decodeIfPresent(String.self, forKey: .monitorDeviceUID)
        monitorChannelOffset = try dec(.monitorChannelOffset, d.monitorChannelOffset); monitorGainDB = try dec(.monitorGainDB, d.monitorGainDB)
    }
    public func matrix(for uid: String?) -> RoutingMatrix { uid.flatMap { routing[$0] } ?? RoutingMatrix() }
}

public final class ConfigStore: @unchecked Sendable {
    private let defaults: UserDefaults, key: String, lock = NSLock()
    private var lastSaved: AppConfig?, _writeCount = 0
    public init(defaults: UserDefaults = .standard, key: String = "config.v1") { self.defaults = defaults; self.key = key }
    public var writeCount: Int { lock.withLock { _writeCount } }

    public func load() -> AppConfig {
        guard let data = defaults.data(forKey: key), let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) else { return AppConfig() }
        lock.withLock { lastSaved = cfg }; return cfg
    }
    @discardableResult
    public func save(_ config: AppConfig) -> Bool {
        guard lock.withLock({ lastSaved != config }), let data = try? JSONEncoder().encode(config) else { return false }
        defaults.set(data, forKey: key); lock.withLock { lastSaved = config; _writeCount += 1 }; return true
    }
}
