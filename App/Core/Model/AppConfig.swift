import Foundation

/// One input → mic route. Gain in dB (≤ -60 means off), pan -1 (left) … 1 (right).
public struct RouteCell: Codable, Equatable, Hashable, Sendable {
    public var input: Int
    public var slot: Int
    public var enabled: Bool
    public var gainDB: Double
    public var pan: Double

    public init(input: Int, slot: Int, enabled: Bool = true, gainDB: Double = 0, pan: Double = 0) {
        self.input = input
        self.slot = slot
        self.enabled = enabled
        self.gainDB = gainDB
        self.pan = pan
    }
}

public struct MicMaster: Codable, Equatable, Hashable, Sendable {
    public var slot: Int
    public var gainDB: Double
    public var muted: Bool

    public init(slot: Int, gainDB: Double = 0, muted: Bool = false) {
        self.slot = slot
        self.gainDB = gainDB
        self.muted = muted
    }
}

/// The routing for one source device. Kept per source UID so switching interfaces doesn't
/// lose a carefully set-up matrix.
public struct RoutingMatrix: Codable, Equatable, Sendable {
    public static let minGainDB = -60.0
    public static let maxGainDB = 24.0

    public var cells: [RouteCell] = []
    public var masters: [MicMaster] = []
    /// Slots that already received default routing (so clearing a mic's routes sticks).
    public var initializedSlots: [Int] = []

    public init() {}

    public func cell(input: Int, slot: Int) -> RouteCell? {
        cells.first { $0.input == input && $0.slot == slot }
    }

    public mutating func setCell(_ cell: RouteCell) {
        var c = cell
        c.gainDB = min(max(c.gainDB, Self.minGainDB), Self.maxGainDB)
        c.pan = min(max(c.pan, -1), 1)
        if let i = cells.firstIndex(where: { $0.input == c.input && $0.slot == c.slot }) {
            cells[i] = c
        } else {
            cells.append(c)
        }
    }

    public mutating func removeCell(input: Int, slot: Int) {
        cells.removeAll { $0.input == input && $0.slot == slot }
    }

    public func master(slot: Int) -> MicMaster {
        masters.first { $0.slot == slot } ?? MicMaster(slot: slot)
    }

    public mutating func setMaster(_ master: MicMaster) {
        var m = master
        m.gainDB = min(max(m.gainDB, Self.minGainDB), Self.maxGainDB)
        if let i = masters.firstIndex(where: { $0.slot == m.slot }) {
            masters[i] = m
        } else {
            masters.append(m)
        }
    }

    /// Forget everything about a slot (the mic was removed).
    public mutating func clearSlot(_ slot: Int) {
        cells.removeAll { $0.slot == slot }
        masters.removeAll { $0.slot == slot }
        initializedSlots.removeAll { $0 == slot }
    }

    /// New mics start with input (slot mod inputs) at unity, centered, on both channels.
    /// Returns true when something was added.
    @discardableResult
    public mutating func ensureDefaults(slots: [Int], inputCount: Int) -> Bool {
        guard inputCount > 0 else { return false }
        var changed = false
        for slot in slots where !initializedSlots.contains(slot) {
            if !cells.contains(where: { $0.slot == slot }) {
                cells.append(RouteCell(input: slot % inputCount, slot: slot))
            }
            initializedSlots.append(slot)
            changed = true
        }
        return changed
    }
}

public struct AppConfig: Codable, Equatable, Sendable {
    public static let feederBufferChoices = [128, 256, 512]

    public var schema = 1
    public var sourceUID: String?
    public var sourceName: String? // shown while the source is disconnected
    public var routing: [String: RoutingMatrix] = [:]
    public var alwaysOn = false
    public var feederBufferFrames = 256
    public var liveMetersWhenIdle = true

    // Live monitoring: these mic slots play on the monitor device as well.
    public var monitoredSlots: [Int] = []
    public var monitorDeviceUID: String? // nil = system default output
    public var monitorChannelOffset = 0  // first channel (0-based) of the stereo pair
    public var monitorGainDB = 0.0

    public init() {}

    // Every key is optional so configs saved by older versions keep loading.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppConfig()
        schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? d.schema
        sourceUID = try c.decodeIfPresent(String.self, forKey: .sourceUID)
        sourceName = try c.decodeIfPresent(String.self, forKey: .sourceName)
        routing = try c.decodeIfPresent([String: RoutingMatrix].self, forKey: .routing) ?? d.routing
        alwaysOn = try c.decodeIfPresent(Bool.self, forKey: .alwaysOn) ?? d.alwaysOn
        feederBufferFrames = try c.decodeIfPresent(Int.self, forKey: .feederBufferFrames) ?? d.feederBufferFrames
        liveMetersWhenIdle = try c.decodeIfPresent(Bool.self, forKey: .liveMetersWhenIdle) ?? d.liveMetersWhenIdle
        monitoredSlots = try c.decodeIfPresent([Int].self, forKey: .monitoredSlots) ?? d.monitoredSlots
        monitorDeviceUID = try c.decodeIfPresent(String.self, forKey: .monitorDeviceUID)
        monitorChannelOffset = try c.decodeIfPresent(Int.self, forKey: .monitorChannelOffset) ?? d.monitorChannelOffset
        monitorGainDB = try c.decodeIfPresent(Double.self, forKey: .monitorGainDB) ?? d.monitorGainDB
    }

    public func matrix(for uid: String?) -> RoutingMatrix {
        uid.flatMap { routing[$0] } ?? RoutingMatrix()
    }
}

/// Dirty-checked JSON persistence in UserDefaults: skips encoding and disk writes when unchanged.
public final class ConfigStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key: String
    private let lock = NSLock()
    private var lastSaved: AppConfig?
    private var _writeCount = 0

    public init(defaults: UserDefaults = .standard, key: String = "config.v1") {
        self.defaults = defaults
        self.key = key
    }

    public var writeCount: Int { lock.withLock { _writeCount } }

    public func load() -> AppConfig {
        guard let data = defaults.data(forKey: key),
              let config = try? JSONDecoder().decode(AppConfig.self, from: data)
        else { return AppConfig() }
        lock.withLock { lastSaved = config }
        return config
    }

    @discardableResult
    public func save(_ config: AppConfig) -> Bool {
        let shouldWrite = lock.withLock { lastSaved != config }
        guard shouldWrite, let data = try? JSONEncoder().encode(config) else { return false }
        defaults.set(data, forKey: key)
        lock.withLock {
            lastSaved = config
            _writeCount += 1
        }
        return true
    }
}
