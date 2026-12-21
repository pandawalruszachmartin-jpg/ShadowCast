import Foundation

/// Google Cast sender integration point (M3).
///
/// The Cast SDK is deliberately not a dependency in M1 — compile safety
/// wins for the first CI check. Verified distribution when we add it:
///   - Official Swift Package: https://github.com/googlecast/google-cast-ios-sdk
///   - Product: GoogleCastDynamic (assets included, no extra linker flags;
///     avoid GoogleCastStatic, which needs manual bundle/linker setup)
///   - Version: 4.8.6 or later (minimum iOS 16; we target iOS 27)
///   - project.yml has the exact package block ready to uncomment
///
/// M3 implementation plan:
///   - GCKCastContext with the Default Media Receiver app ID
///     (kGCKDefaultMediaReceiverApplicationID — no receiver registration
///     or hosting needed, same as M0)
///   - Cast button (GCKUICastButton) in ContentView for device picking;
///     NSBonjourServices/NSLocalNetworkUsageDescription are already in
///     Info.plist
///   - On session start + first segments flowing: load the stream URL
///     as live media (GCKMediaInformation, streamType .live,
///     contentType "application/x-mpegURL")
///   - Handle session suspension when the app backgrounds: playback is
///     pulled by the TV, so it should survive; verify on device
///   - Stall recovery: if the receiver falls behind or errors, reload
///     at the live edge (M4)
@MainActor
final class CastManager: ObservableObject {

    enum State: Equatable {
        case notIntegrated
        case discovering
        case connected(deviceName: String)
        case playing(deviceName: String)
        case failed(String)

        var label: String {
            switch self {
            case .notIntegrated: return "Not integrated yet (M3)"
            case .discovering: return "Looking for Chromecasts…"
            case .connected(let name): return "Connected: \(name)"
            case .playing(let name): return "Playing on \(name)"
            case .failed(let message): return "Cast failed: \(message)"
            }
        }
    }

    @Published private(set) var state: State = .notIntegrated

    /// Begin Chromecast discovery. M3.
    func startDiscovery() {
        // TODO(M3): initialize GCKCastContext, start discovery.
    }

    /// Tell the connected Chromecast to play the live stream. M3.
    func load(streamURL: URL) {
        // TODO(M3): GCKRemoteMediaClient.loadMedia with streamType .live.
        _ = streamURL
    }

    /// Stop playback / end the Cast session.
    func stop() {
        // TODO(M3): stop media, end session.
        if state != .notIntegrated {
            state = .notIntegrated
        }
    }
}
