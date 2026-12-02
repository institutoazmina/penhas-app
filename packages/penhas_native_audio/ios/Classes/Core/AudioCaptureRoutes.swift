import Foundation

/// Versioned wire-protocol paths; only the backend origin is deployment-specific.
enum AudioCaptureRoutes {
    static let identity = "/me/audio-capture/v1/identity"
    static let keys = "/me/audio-capture/v1/keys"
    private static let sessions = "/me/audio-capture/v1/sessions"

    static func recordsUpload(session: String) -> String {
        "\(sessions)/\(session)/records/upload"
    }
}
