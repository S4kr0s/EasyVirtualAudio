import CoreAudio
import DAFShared
import Foundation

/// Snapshot of a device's identity and input/output layout.
public struct AudioDevice: Hashable, Sendable, Identifiable {
    public let id: AudioObjectID
    public let uid: String
    public let name: String
    public let inputChannels: Int
    public let outputChannels: Int
    public let nominalRate: Double
    public let isAlive: Bool

    /// One of our own devices (feeder or mic slot): never offered as a source.
    public var isOurs: Bool { uid.hasPrefix(DAF_MIC_UID_PREFIX) || uid == DAF_FEEDER_UID }

    public static func load(_ id: AudioObjectID) -> AudioDevice? {
        guard let uid = HAL.getString(id, kAudioDevicePropertyDeviceUID) else { return nil }
        return AudioDevice(
            id: id,
            uid: uid,
            name: HAL.getString(id, kAudioObjectPropertyName) ?? uid,
            inputChannels: channelCount(id, kAudioObjectPropertyScopeInput),
            outputChannels: channelCount(id, kAudioObjectPropertyScopeOutput),
            nominalRate: (try? HAL.get(id, kAudioDevicePropertyNominalSampleRate, initial: Float64(0))) ?? 0,
            isAlive: (HAL.getUInt32(id, kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0)
    }

    public static func channelCount(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        var addr = HAL.address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        let minSize = UInt32(MemoryLayout<AudioBufferList>.size)
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size >= minSize else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr, size >= minSize else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// Per-channel names where the driver provides them ("Mic/Line 1"), else "Input n".
    public static func inputChannelNames(_ id: AudioObjectID, count: Int) -> [String] {
        (0..<count).map { index in
            let name = HAL.getString(
                id, kAudioObjectPropertyElementName, kAudioObjectPropertyScopeInput,
                AudioObjectPropertyElement(index + 1))
            if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty {
                return name
            }
            return String(localized: "Input \(index + 1)")
        }
    }

    public static func isRunningSomewhere(_ id: AudioObjectID) -> Bool {
        (HAL.getUInt32(id, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0
    }
}

public enum DeviceCatalog {
    public static func deviceIDs() -> [AudioObjectID] {
        HAL.objectIDs(HAL.system, kAudioHardwarePropertyDevices)
    }

    public static func devices() -> [AudioDevice] {
        deviceIDs().compactMap(AudioDevice.load)
    }

    /// Devices that can feed the virtual mics: anything with inputs that isn't ours.
    public static func sourceCandidates(in all: [AudioDevice]? = nil) -> [AudioDevice] {
        (all ?? devices()).filter { $0.inputChannels > 0 && !$0.isOurs && $0.isAlive }
    }

    public static func outputCandidates(in all: [AudioDevice]? = nil) -> [AudioDevice] {
        (all ?? devices()).filter { $0.outputChannels > 0 && !$0.isOurs && $0.isAlive }
    }

    /// The preferred default source: the device with the most inputs (the audio interface).
    public static func preferredSource(in candidates: [AudioDevice]) -> AudioDevice? {
        candidates.max { a, b in
            a.inputChannels != b.inputChannels ? a.inputChannels < b.inputChannels : a.name > b.name
        }
    }
}
