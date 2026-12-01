@testable import DAFCore
import CoreAudio
import Foundation
import Testing

/// Strings tables of the app (App/Resources/<lang>.lproj), loaded as plain bundles.
enum AppStrings {
    static let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("App/Resources")
    static func bundle(_ language: String) -> Bundle {
        Bundle(url: resources.appendingPathComponent("\(language).lproj"))!
    }
}

@Suite("Localization")
struct LocalizationTests {
    @Test func newMicsGetLocalizedDefaultNames() {
        #expect(MicSlotConfig.defaultName(1, bundle: AppStrings.bundle("en")) == "Virtual Mic 2")
        #expect(MicSlotConfig.defaultName(1, bundle: AppStrings.bundle("de")) == "Virtuelles Mikro 2")
    }

    /// Every count in the string tables goes through plural rules. The scan reads the English
    /// table and classifies every number in it: a key with an integer placeholder is a count
    /// unless it is listed below as a position or a unit, and a count needs a rule in both
    /// stringsdicts whose singular differs from its plural. Any "%@" may be a count in disguise
    /// ("%@ people", "People (%@) are waiting."), so every key with a "%@" must be listed below
    /// with what it holds. A new count string ("%lld people", "%@ people") fails until it has a rule.
    @Test func everyCountFormatHasPluralRules() throws {
        // Integers that are not counts: positions and units, which have no plural forms here.
        let numbersNotCounts: Set<String> = [
            "Input %lld", "Virtual Mic %lld", "Invalid slot %lld.", // positions
            "%@ · %lld Hz → virtual mics at %lld Hz", // a unit (Hz)
        ]
        // Every key with a "%@", and what the %@ holds; none is a count. Decimals (ms, ppm and the
        // latency error) are always shown with one fraction digit ("+1.0"), which is plural in
        // English and German (CLDR: a visible fraction digit is "other").
        let textNotCounts: Set<String> = [
            // device, app and mic names
            "%@ (disconnected)", "%@ is in use", "%@ is not connected.", "%@ is using this mic. It will lose its input.",
            "Live — %@ in use by %@", "Live — monitoring on %@", "Monitor this mic on %@",
            "Monitoring %@ on %@ (starts with capture).", "Monitoring %@ on %@.",
            "Monitoring %@, but no output device is available.", "Receiving digital silence from %@.",
            "Route %@ → %@", "System default (%@)", "“%@” is too long.", "%@ · %lld Hz → virtual mics at %lld Hz",
            // error texts and versions
            "Couldn't start audio: %@", "Couldn't start monitoring: %@", "Couldn't update the virtual mics: %@",
            "Incompatible (%@)", "Installed %@", "Installed %@ — an update is bundled",
            // channel numbers (L1, R1)
            "L%@", "R%@",
            // decimals with a unit
            "%@ ppm", "%@ ppm (locked)", "%lld frames (%@ ms)", "%@ ms, %@ ppm, %lld resyncs",
            "%@ ms (error %@ frames)",
        ]
        let table = try #require(NSDictionary(contentsOf: AppStrings.resources
            .appendingPathComponent("en.lproj/Localizable.strings")) as? [String: String])
        for key in numbersNotCounts.union(textNotCounts) {
            #expect(table[key] != nil, "\(key) is listed here but no longer in the table")
        }
        let integer = try NSRegularExpression(pattern: #"%(?:\d+\$)?(?:lld|ld|d|llu|lu|u|i)"#)
        let text = try NSRegularExpression(pattern: #"%(?:\d+\$)?@"#)
        let placeholder = try NSRegularExpression(pattern: #"%(lld|@)"#)
        var counted: [String] = []
        for key in table.keys.sorted() {
            let range = NSRange(key.startIndex..., in: key)
            if text.firstMatch(in: key, range: range) != nil {
                #expect(textNotCounts.contains(key),
                        "\(key): a count must be %lld with a plural rule; if it is a name or unit, list it in textNotCounts")
            }
            if integer.firstMatch(in: key, range: range) != nil, !numbersNotCounts.contains(key) {
                counted.append(key)
            }
        }
        #expect(counted.contains("%@ ms, %@ ppm, %lld resyncs") && counted.contains("%lld inputs"))
        for language in ["en", "de"] {
            let rules = try #require(NSDictionary(contentsOf: AppStrings.resources
                .appendingPathComponent("\(language).lproj/Localizable.stringsdict")) as? [String: Any])
            let bundle = AppStrings.bundle(language)
            for key in counted {
                #expect(rules[key] != nil, "\(language): no plural rule for \(key)")
                let format = bundle.localizedString(forKey: key, value: nil, table: nil)
                func render(_ n: Int64) -> String {
                    let specs = placeholder.matches(in: key, range: NSRange(key.startIndex..., in: key))
                        .map { String(key[Range($0.range(at: 1), in: key)!]) }
                    let args: [CVarArg] = specs.map { $0 == "lld" ? n as CVarArg : "0.5" as NSString }
                    return withVaList(args) { NSString(format: format, locale: Locale(identifier: language), arguments: $0) as String }
                }
                let one = render(1), two = render(2)
                #expect(one.replacingOccurrences(of: "1", with: "2") != two,
                        "\(language): \(key) reads the same for 1 and 2: \(one) / \(two)")
            }
        }
        let de = AppStrings.bundle("de")
        #expect(String.localizedStringWithFormat(de.localizedString(forKey: "%lld inputs", value: nil, table: nil), Int64(1)) == "1 Eingang")
        #expect(String.localizedStringWithFormat(de.localizedString(forKey: "%lld inputs", value: nil, table: nil), Int64(8)) == "8 Eingänge")
        #expect(String.localizedStringWithFormat(de.localizedString(forKey: "%@ ms, %@ ppm, %lld resyncs", value: nil, table: nil),
                                                 "0,5", "+1,0", Int64(1)) == "0,5 ms, +1,0 ppm, 1 Resync")
    }

    /// Every Info.plist text shown to the user (the microphone prompt, the About copyright) is in
    /// both InfoPlist.strings tables, so the German app never falls back to English for one.
    @Test func infoPlistTextsAreInBothLanguages() throws {
        func keys(_ language: String) throws -> Set<String> {
            let table = try #require(NSDictionary(contentsOf: AppStrings.resources
                .appendingPathComponent("\(language).lproj/InfoPlist.strings")) as? [String: String])
            return Set(table.keys)
        }
        let en = try keys("en"), de = try keys("de")
        #expect(en == de, "InfoPlist.strings differ: en only \(en.subtracting(de)), de only \(de.subtracting(en))")
        #expect(en.isSuperset(of: ["NSMicrophoneUsageDescription", "NSHumanReadableCopyright"]))
    }

    @Test func frameCountsHaveASingular() {
        for (language, one, two) in [("en", "1 frame", "2 frames"), ("de", "1 Frame", "2 Frames")] {
            let bundle = AppStrings.bundle(language)
            let count = bundle.localizedString(forKey: "%lld frames", value: nil, table: nil)
            #expect(String.localizedStringWithFormat(count, Int64(1)) == one)
            #expect(String.localizedStringWithFormat(count, Int64(2)) == two)
            let choice = bundle.localizedString(forKey: "%lld frames (%@ ms)", value: nil, table: nil)
            #expect(String.localizedStringWithFormat(choice, Int64(1), "0.1") == "\(one) (0.1 ms)")
        }
    }

    @Test func freshDriversFirstMicIsLocalizedOnce() {
        let fresh = [MicSlotConfig(slot: 0, name: "Virtual Mic 1")]
        let german = { MicSlotConfig.defaultName($0, bundle: AppStrings.bundle("de")) }
        let english = { MicSlotConfig.defaultName($0, bundle: AppStrings.bundle("en")) }
        let renamed = FirstMicLocalizer.rename(mics: fresh, alreadyDone: false, localizedName: german)
        #expect(renamed == MicSlotConfig(slot: 0, name: "Virtuelles Mikro 1"))
        #expect(renamed?.uid == fresh[0].uid)
        #expect(FirstMicLocalizer.rename(mics: fresh, alreadyDone: false, localizedName: english) == nil)
        #expect(FirstMicLocalizer.rename(mics: fresh, alreadyDone: true, localizedName: german) == nil)
    }

    @Test func userAndLegacyNamesAreNeverTouched() {
        let german = { MicSlotConfig.defaultName($0, bundle: AppStrings.bundle("de")) }
        for mics in [[MicSlotConfig(slot: 0, name: "Discord Mic 1")],
                     [MicSlotConfig(slot: 0, name: "Stream")],
                     [MicSlotConfig(slot: 1, name: "Virtual Mic 2")], // a later slot the user kept, slot 0 removed
                     [MicSlotConfig(slot: 0, name: "Virtual Mic 1"), MicSlotConfig(slot: 1, name: "Virtual Mic 2")]] {
            #expect(FirstMicLocalizer.rename(mics: mics, alreadyDone: false, localizedName: german) == nil)
        }
    }

    @Test func installerFailuresShowLocalizedTextWithoutRawOutput() throws {
        let raw = "driver-swap: installed driver fails verification (-1)"
        let error = try #require(DriverInstaller.InstallerError.from(status: 1, stderr: raw + "\n"))
        #expect(error.details == raw)
        let english = error.localizedMessage(bundle: AppStrings.bundle("en"))
        let german = error.localizedMessage(bundle: AppStrings.bundle("de"))
        #expect(english.hasPrefix("The driver could not be changed."))
        #expect(german.hasPrefix("Der Treiber konnte nicht geändert werden."))
        #expect(!english.contains("driver-swap") && !german.contains("driver-swap"))
        #expect(DriverInstaller.InstallerError.from(status: 1, stderr: "execution error: User canceled. (-128)") == .cancelled)
        #expect(DriverInstaller.InstallerError.from(status: 0, stderr: "") == nil)
    }

    @Test func legacyOnlyInstallCountsAsInstalled() throws {
        let hal = FileManager.default.temporaryDirectory.appendingPathComponent("hal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: hal) }
        try FileManager.default.createDirectory(at: hal, withIntermediateDirectories: true)
        #expect(!DriverInstaller.isInstalled(inHALFolder: hal))
        try FileManager.default.createDirectory(at: hal.appendingPathComponent("DiscordAudioFix.driver"),
                                                withIntermediateDirectories: true)
        #expect(DriverInstaller.isInstalled(inHALFolder: hal))
        // A legacy link whose target is gone is still installed: Uninstall removes it.
        try FileManager.default.removeItem(at: hal.appendingPathComponent("DiscordAudioFix.driver"))
        try FileManager.default.createSymbolicLink(atPath: hal.appendingPathComponent("DiscordAudioFix.driver").path,
                                                   withDestinationPath: hal.appendingPathComponent("gone.driver").path)
        #expect(DriverInstaller.isInstalled(inHALFolder: hal))
    }
    /// A failure shown in the status line carries no English: a HAL error shows only its code,
    /// a validation problem its own (localized) text.
    @Test func halFailuresShowNoEnglishDetail() {
        #expect(userFacingDetail(HALError(-50, "engine start")) == "-50")
        #expect(userFacingDetail(HALError(1_852_797_029, "engine start")) == "'nope'")
        let problem = HALError(kAudioHardwareIllegalOperationError, "x", userMessage: "Mikronamen müssen eindeutig sein.")
        #expect(userFacingDetail(problem) == "Mikronamen müssen eindeutig sein.")
    }
}
