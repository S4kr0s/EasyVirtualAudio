// Checks a release's appcast before it is published:
//   swift scripts/verify-appcast.swift appcast.xml EasyVirtualAudio-X.Y.Z.pkg EasyVirtualAudio.app X.Y.Z BUILD
// The enclosure's EdDSA signature must verify against the .pkg bytes with the SUPublicEDKey
// the built app carries, so a release signed with the wrong private key never goes out.
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("verify-appcast: \(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 6 else { fail("usage: verify-appcast.swift appcast.xml file.pkg App.app version build") }
let (appcastPath, pkgPath, appPath, version, build) = (args[1], args[2], args[3], args[4], args[5])

guard let info = NSDictionary(contentsOfFile: appPath + "/Contents/Info.plist"),
      let keyString = info["SUPublicEDKey"] as? String,
      let keyData = Data(base64Encoded: keyString),
      let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData)
else { fail("the app has no usable SUPublicEDKey") }
guard info["CFBundleShortVersionString"] as? String == version, info["CFBundleVersion"] as? String == build
else { fail("the app's version fields don't match \(version) (\(build))") }

guard let pkg = FileManager.default.contents(atPath: pkgPath) else { fail("can't read \(pkgPath)") }
guard let xml = try? XMLDocument(contentsOf: URL(fileURLWithPath: appcastPath)) else { fail("appcast is not XML") }
let items = (try? xml.nodes(forXPath: "/rss/channel/item")) ?? []
guard items.count == 1, let item = items.first as? XMLElement else { fail("expected one item, found \(items.count)") }

func text(_ name: String) -> String? { item.elements(forName: name).first?.stringValue }
guard text("sparkle:version") == build else { fail("sparkle:version is not \(build)") }
guard text("sparkle:shortVersionString") == version else { fail("sparkle:shortVersionString is not \(version)") }
guard let enclosure = item.elements(forName: "enclosure").first else { fail("no enclosure") }
func attr(_ name: String) -> String? { enclosure.attribute(forName: name)?.stringValue }

guard attr("sparkle:installationType") == "package" else { fail("installationType must be \"package\"") }
guard attr("length") == String(pkg.count) else { fail("length \(attr("length") ?? "-") != \(pkg.count) bytes") }
let expectedURL = "https://github.com/S4kr0s/EasyVirtualAudio/releases/download/v\(version)/"
    + URL(fileURLWithPath: pkgPath).lastPathComponent
guard attr("url") == expectedURL else { fail("url \(attr("url") ?? "-") != \(expectedURL)") }
guard let signature = attr("sparkle:edSignature").flatMap({ Data(base64Encoded: $0) }) else { fail("no edSignature") }
guard publicKey.isValidSignature(signature, for: pkg) else {
    fail("the EdDSA signature does not match the app's SUPublicEDKey (wrong private key?)")
}
print("verify-appcast: ok (\(version) build \(build), \(pkg.count) bytes, signature valid)")
