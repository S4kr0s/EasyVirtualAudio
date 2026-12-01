import AVFoundation
import Foundation

public enum MicPermission: String, Sendable {
    case authorized, denied, notDetermined, restricted
}

/// Microphone (TCC) access. Without it macOS hands Core Audio input IOProcs digital silence.
public enum Permissions {
    public static func microphone() -> MicPermission {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .denied
        }
    }

    public static func requestMicrophone() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    public static let privacySettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
}
