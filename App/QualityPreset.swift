import Foundation

/// Encoding quality presets.
///
/// The size is a fixed landscape *canvas* (fix10): every frame is
/// letterbox/pillarbox-fit inside it by the encoder stage, so the
/// stream resolution never changes when the phone rotates. Capture
/// itself runs at native resolution.
enum QualityPreset: String, CaseIterable, Identifiable {
    case low
    case balanced
    case high

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .low: return "Low"
        case .balanced: return "Balanced"
        case .high: return "High"
        }
    }

    /// Bounding box the encoded video must fit within, in pixels.
    var maxWidth: Int {
        switch self {
        case .low: return 960
        case .balanced: return 1280
        case .high: return 1920
        }
    }

    var maxHeight: Int {
        switch self {
        case .low: return 540
        case .balanced: return 720
        case .high: return 1080
        }
    }

    /// Target H.264 video bitrate.
    var videoBitrate: Int {
        switch self {
        case .low: return 1_500_000
        case .balanced: return 3_000_000
        case .high: return 6_000_000
        }
    }

    /// AAC-LC audio bitrate (stereo, 48 kHz).
    var audioBitrate: Int { 128_000 }

    var framesPerSecond: Int { 30 }

    /// fix10: fixed landscape TV canvas. The encoded stream is
    /// ALWAYS this size; portrait content is pillarboxed inside it
    /// and landscape content letterboxed (VideoToolbox pixel-transfer
    /// letterbox scaling). The Default Media Receiver locks display
    /// aspect at load and never re-reads it (fix9's Cast reload did
    /// not fix the portrait window on-device), so the stream
    /// resolution must simply never change on rotation.
    var canvasWidth: Int { maxWidth }
    var canvasHeight: Int { maxHeight }

    var summary: String {
        "\(maxWidth)×\(maxHeight) canvas · \(videoBitrate / 1_000_000) Mbps · \(framesPerSecond) fps"
    }
}
