import DAFCore
import EasyKit
import Foundation
import Testing

/// The app's pre-1.0 preferences import, run with the app's real marker against throwaway
/// domains (the real ones are never touched).
@MainActor
@Suite("Legacy preferences migration", .serialized)
struct MigrationTests {
    private let old = "de.sakros.EasyVirtualAudio.tests.legacy.\(UUID().uuidString)"
    private let new = "de.sakros.EasyVirtualAudio.tests.new.\(UUID().uuidString)"
    private let defaults = UserDefaults.standard

    private func migrate() throws -> Bool {
        try LegacyMigration.run(oldDomain: old, newDomain: new, marker: AppIdentity.migrationMarker)
    }

    private func cleanUp() {
        defaults.removePersistentDomain(forName: old)
        defaults.removePersistentDomain(forName: new)
    }

    @Test func importsLegacyConfigOnFirstLaunch() throws {
        defer { cleanUp() }
        let config = Data("{\"routing\":{}}".utf8)
        defaults.setPersistentDomain(["config.v1": config], forName: old)
        #expect(try migrate())
        let domain = try #require(defaults.persistentDomain(forName: new))
        #expect(domain["config.v1"] as? Data == config)
        #expect(domain[AppIdentity.migrationMarker] as? Bool == true)
        #expect(defaults.persistentDomain(forName: old)?["config.v1"] as? Data == config, "legacy domain is kept")
    }

    @Test func freshInstallWithoutLegacyDomainOnlySetsTheMarker() throws {
        defer { cleanUp() }
        #expect(try migrate())
        let domain = try #require(defaults.persistentDomain(forName: new))
        #expect(domain.keys.sorted() == [AppIdentity.migrationMarker])
    }

    @Test func existingNewValuesWinOverLegacyOnes() throws {
        defer { cleanUp() }
        defaults.setPersistentDomain(["config.v1": Data("old".utf8), "onlyOld": 1], forName: old)
        defaults.setPersistentDomain(["config.v1": Data("new".utf8)], forName: new)
        #expect(try migrate())
        let domain = try #require(defaults.persistentDomain(forName: new))
        #expect(domain["config.v1"] as? Data == Data("new".utf8))
        #expect(domain["onlyOld"] as? Int == 1)
    }

    @Test func secondRunImportsNothing() throws {
        defer { cleanUp() }
        defaults.setPersistentDomain(["config.v1": Data("a".utf8)], forName: old)
        #expect(try migrate())
        defaults.setPersistentDomain(["config.v1": Data("a".utf8), "later": true], forName: old)
        #expect(try migrate() == false)
        #expect(defaults.persistentDomain(forName: new)?["later"] == nil)
    }

    @Test func appUsesTheRealIdentifiers() {
        #expect(AppIdentity.bundleID == "de.sakros.EasyVirtualAudio")
        #expect(AppIdentity.legacyPreferencesDomain == "local.discordaudiofix.app")
    }
}
