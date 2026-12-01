/// The app's identifiers in one place. The driver's identifiers live in daf_protocol.h.
public enum AppIdentity {
    /// Bundle ID and preferences domain since 1.0.
    public static let bundleID = "de.sakros.EasyVirtualAudio"
    /// Preferences domain of the app before 1.0 (DiscordAudioFix); imported once on first launch.
    public static let legacyPreferencesDomain = "local.discordaudiofix.app"
    /// Key EasyKit's LegacyMigration sets in the new domain once the import ran.
    public static let migrationMarker = "EasyKit.migrated"
}
