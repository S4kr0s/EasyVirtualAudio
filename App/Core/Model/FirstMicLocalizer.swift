import DAFShared
import Foundation

/// A fresh driver has no user locale, so it names its first mic in English ("Virtual Mic 1").
/// The app renames that one mic to its localized default once. Names the user chose, names
/// from before 1.0 ("Discord Mic 1") and every UID stay as they are.
public enum FirstMicLocalizer {
    public static let markerKey = "didLocalizeFirstMic"

    /// The rename to apply, or nil. `alreadyDone` is the marker; callers set it once this returns
    /// nil with a usable driver (nothing to rename, or the rename has landed), so a later manual
    /// rename back to the English name is respected and a dropped rename is retried.
    public static func rename(mics: [MicSlotConfig], alreadyDone: Bool,
                              localizedName: (Int) -> String = MicSlotConfig.defaultName) -> MicSlotConfig? {
        guard !alreadyDone, mics.count == 1, let mic = mics.first, mic.slot == 0,
              mic.name == MicSlotConfig.driverFallbackName(mic.slot)
        else { return nil }
        let name = localizedName(mic.slot)
        return name == mic.name ? nil : MicSlotConfig(slot: mic.slot, name: name)
    }
}
