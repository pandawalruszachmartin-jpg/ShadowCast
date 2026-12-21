import Foundation

/// Encoding quality presets.
///
/// The size is a *bounding box*: the captured frame is fit inside it with
/// aspect preserved (a portrait phone screen pillarboxes on a 16:9 TV).
/// Fitting/downscaling happens in the encoder stage (M2); capture itself
/// runs at native resolution in M1 so we can see real frame stats.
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

    /// fix7: orientation-aware bounding box. The preset size above is
    /// the landscape box; portrait content gets the transposed box
    /// (Balanced: 720×1280 portrait, 1280×720 landscape) instead of
    /// being squeezed into a ~332×720 pillarbox.
    func boundingBox(isLandscape: Bool) -> (width: Int, height: Int) {
        isLandscape ? (maxWidth, maxHeight) : (maxHeight, maxWidth)
    }

    var summary: String {
        "\(maxWidth)×\(maxHeight) · \(videoBitrate / 1_000_000) Mbps · \(framesPerSecond) fps"
    }
}
