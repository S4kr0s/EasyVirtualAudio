import DAFShared
import Foundation
import OSLog

/// Installs/updates/removes the HAL driver bundled inside the app, via an administrator prompt.
/// The scripts restart coreaudiod, which briefly interrupts all audio on the Mac.
public enum DriverInstaller {
    public static let halFolder = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL")
    public static let installedURL = halFolder.appendingPathComponent("EasyVirtualAudio.driver")
    /// The same driver under its pre-1.0 name; the install and uninstall scripts remove it.
    public static let legacyInstalledURL = halFolder.appendingPathComponent("DiscordAudioFix.driver")

    /// Contents/Library/Drivers/EasyVirtualAudio.driver inside the running app (memoized once).
    public static let embeddedURL: URL? = {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/Drivers/EasyVirtualAudio.driver")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }()

    public static func buildID(ofDriverAt url: URL) -> String? {
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return dict[DAF_INFO_BUILD_ID_KEY] as? String
    }

    public static let embeddedBuildID: String? = embeddedURL.flatMap(buildID(ofDriverAt:))

    /// True when either the current or the pre-1.0 bundle is installed, so "Uninstall…" also
    /// works on a Mac that only has the old DiscordAudioFix.driver.
    public static var isInstalled: Bool { isInstalled(inHALFolder: halFolder) }

    static func isInstalled(inHALFolder folder: URL) -> Bool {
        // attributesOfItem does not follow symlinks: a legacy link whose target is gone is still
        // in the HAL folder, and the uninstall script removes it.
        ["EasyVirtualAudio.driver", "DiscordAudioFix.driver"].contains {
            (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent($0).path)) != nil
        }
    }

    public static func install() throws {
        guard let driver = embeddedURL,
              let script = Bundle.main.url(forResource: "install-driver", withExtension: "sh")
        else { throw InstallerError.missingResources }
        try runPrivileged(script: script, arguments: [driver.path])
    }

    public static func uninstall() throws {
        guard let script = Bundle.main.url(forResource: "uninstall-driver", withExtension: "sh")
        else { throw InstallerError.missingResources }
        try runPrivileged(script: script, arguments: [])
    }

    /// What the user sees is localized; the script's raw output only goes to the log
    /// (`make logs`) and stays available as `details` for diagnostics.
    public enum InstallerError: Error, CustomStringConvertible, Equatable {
        case missingResources
        case cancelled
        case failed(details: String)

        public var description: String { localizedMessage(bundle: .main) }

        public func localizedMessage(bundle: Bundle) -> String {
            switch self {
            case .missingResources:
                return String(localized: "The app is missing the driver or its install script. Download EasyVirtualAudio again.",
                              bundle: bundle)
            case .cancelled:
                return String(localized: "Cancelled.", bundle: bundle)
            case .failed:
                return String(localized: "The driver could not be changed. The previous driver was kept. Details are in Console under de.sakros.EasyVirtualAudio.",
                              bundle: bundle)
            }
        }

        public var details: String? {
            if case let .failed(details) = self { return details }
            return nil
        }

        /// Maps the admin prompt's exit status and stderr to an error.
        static func from(status: Int32, stderr: String) -> InstallerError? {
            guard status != 0 else { return nil }
            if stderr.contains("-128") { return .cancelled }
            return .failed(details: stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static let log = Logger(subsystem: "de.sakros.EasyVirtualAudio", category: "DriverInstaller")

    /// Blocking. Runs `/bin/sh script args…` as root through the standard admin prompt.
    static func runPrivileged(script: URL, arguments: [String]) throws {
        func quoted(_ s: String) -> String {
            "quoted form of \"" + s.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let command = (["\"/bin/sh\"", quoted(script.path)] + arguments.map(quoted)).joined(separator: " & \" \" & ")
        let source = "do shell script \(command) with administrator privileges"

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = Pipe()
        try process.run()
        // Read before waiting: a full pipe would otherwise block the script forever.
        let stderr = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        if let error = InstallerError.from(status: process.terminationStatus, stderr: stderr) {
            if let details = error.details {
                log.error("\(script.lastPathComponent, privacy: .public) failed: \(details, privacy: .public)")
            }
            throw error
        }
    }
}
