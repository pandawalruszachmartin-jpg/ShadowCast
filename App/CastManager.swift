import Foundation
import GoogleCast
import SwiftUI
import UIKit

/// Google Cast sender (M3).
///
/// Uses the official Cast iOS SDK (Swift Package
/// https://github.com/googlecast/google-cast-ios-sdk, product
/// GoogleCastDynamic) with the Default Media Receiver — no receiver
/// registration or hosting, same receiver M0 proved against the GZRNL.
///
/// Flow: the GCKUICastButton in ContentView handles discovery UI and
/// device picking. When a session starts, CaptureManager notices (via
/// its stats timer) that we're connected + capturing + segments are
/// flowing, and calls load(streamURL:). The TV then pulls the HLS
/// stream from the phone's HTTP server itself.
///
/// Background behavior: suspendSessionsWhenBackgrounded is OFF because
/// this app stays alive in the background while mirroring (screen-
/// capture + audio background modes) and must keep serving segments;
/// the Cast session staying connected lets us stop/reload cleanly.
/// Playback itself is pulled by the TV, so it doesn't depend on the
/// sender connection moment-to-moment.
///
/// All Cast SDK calls happen on the main thread (SDK requirement);
/// this class is @MainActor and listener callbacks hop to it.
@MainActor
final class CastManager: NSObject, ObservableObject {

    enum State: Equatable {
        case disconnected
        case connected(deviceName: String)
        case playing(deviceName: String)
        case failed(String)

        var label: String {
            switch self {
            case .disconnected: return "Not connected — tap the Cast button"
            case .connected(let name): return "Connected: \(name)"
            case .playing(let name): return "Playing on \(name)"
            case .failed(let message): return "Cast failed: \(message)"
            }
        }
    }

    @Published private(set) var state: State = .disconnected
    /// fix5 diagnostics: a climbing load count means a reload loop
    /// (each reload restarts receiver playback = picture jumps).
    @Published private(set) var loadCount = 0
    @Published private(set) var lastLoadError: String?

    /// Fired when a media load request fails, so CaptureManager can
    /// retry on its next timer tick instead of assuming success.
    var onLoadFailed: (() -> Void)?

    private static var contextInitialized = false
    private var deviceName: String?
    private var loadRequest: GCKRequest?

    override init() {
        super.init()
        Self.initializeCastContextIfNeeded()
        GCKCastContext.sharedInstance().sessionManager.add(self)
        // A session may already exist (resumed after app restart).
        if let session = GCKCastContext.sharedInstance().sessionManager.currentCastSession {
            deviceName = session.device.friendlyName
            state = .connected(deviceName: session.device.friendlyName ?? "Chromecast")
        }
    }

    private static func initializeCastContextIfNeeded() {
        guard !contextInitialized else { return }
        contextInitialized = true
        let criteria = GCKDiscoveryCriteria(applicationID: kGCKDefaultMediaReceiverApplicationID)
        let options = GCKCastOptions(discoveryCriteria: criteria)
        options.physicalVolumeButtonsWillControlDeviceVolume = true
        // We stay alive in the background while mirroring; keep the
        // session connected instead of suspending it.
        options.suspendSessionsWhenBackgrounded = false
        // Ending the session should stop the receiver app on the TV.
        options.stopReceiverApplicationWhenEndingSession = true
        GCKCastContext.setSharedInstanceWith(options)
        // No expanded media controls: this is a mirroring app, not a
        // media player; the status card is the control surface.
        GCKCastContext.sharedInstance().useDefaultExpandedMediaControls = false
    }

    var isConnected: Bool {
        switch state {
        case .connected, .playing: return true
        case .disconnected, .failed: return false
        }
    }

    // MARK: - Media control

    /// Tell the connected Chromecast to play the live stream.
    /// Returns false if there's no session to load on.
    @discardableResult
    func load(streamURL: URL) -> Bool {
        guard let session = GCKCastContext.sharedInstance().sessionManager.currentCastSession,
              let remoteMediaClient = session.remoteMediaClient else {
            return false
        }
        let builder = GCKMediaInformationBuilder(contentURL: streamURL)
        builder.streamType = .live
        builder.contentType = "application/x-mpegURL"
        builder.streamDuration = .infinity
        let metadata = GCKMediaMetadata()
        metadata.setString("ShadowCast", forKey: kGCKMetadataKeyTitle)
        builder.metadata = metadata
        let mediaInfo = builder.build()

        let loadOptions = GCKMediaLoadOptions()
        loadOptions.autoplay = true
        loadOptions.playPosition = 0
        let request = remoteMediaClient.loadMedia(mediaInfo, with: loadOptions)
        request.delegate = self
        loadRequest = request
        loadCount += 1
        NSLog("ShadowCast: Cast load requested: %@", streamURL.absoluteString)
        return true
    }

    /// Stop playback on the TV but keep the session connected, so
    /// restarting mirroring can reload without re-picking the device.
    func stopPlayback() {
        if let session = GCKCastContext.sharedInstance().sessionManager.currentCastSession {
            _ = session.remoteMediaClient?.stop()
        }
        if case .playing = state, let deviceName {
            state = .connected(deviceName: deviceName)
        }
    }

    /// End the Cast session entirely (TV returns to ambient/home).
    func disconnect() {
        GCKCastContext.sharedInstance().sessionManager.endSessionAndStopCasting(true)
        deviceName = nil
        state = .disconnected
    }
}

// MARK: - Session lifecycle

extension CastManager: GCKSessionManagerListener {
    nonisolated func sessionManager(_ sessionManager: GCKSessionManager,
                                    didStart session: GCKSession) {
        let name = session.device.friendlyName ?? "Chromecast"
        Task { @MainActor in
            deviceName = name
            state = .connected(deviceName: name)
            NSLog("ShadowCast: Cast session started: %@", name)
        }
    }

    nonisolated func sessionManager(_ sessionManager: GCKSessionManager,
                                    didResumeSession session: GCKSession) {
        let name = session.device.friendlyName ?? "Chromecast"
        Task { @MainActor in
            deviceName = name
            if case .playing = state {
                state = .playing(deviceName: name)
            } else {
                state = .connected(deviceName: name)
            }
            NSLog("ShadowCast: Cast session resumed: %@", name)
        }
    }

    nonisolated func sessionManager(_ sessionManager: GCKSessionManager,
                                    didEnd session: GCKSession,
                                    withError error: Error?) {
        Task { @MainActor in
            deviceName = nil
            loadRequest = nil
            if let error {
                state = .failed(error.localizedDescription)
            } else {
                state = .disconnected
            }
            NSLog("ShadowCast: Cast session ended")
        }
    }

    nonisolated func sessionManager(_ sessionManager: GCKSessionManager,
                                    didFailToStart session: GCKSession,
                                    withError error: Error) {
        Task { @MainActor in
            state = .failed(error.localizedDescription)
            NSLog("ShadowCast: Cast session failed to start: %@", error.localizedDescription)
        }
    }
}

// MARK: - Load request tracking

extension CastManager: GCKRequestDelegate {
    nonisolated func requestDidComplete(_ request: GCKRequest) {
        Task { @MainActor in
            if let deviceName {
                state = .playing(deviceName: deviceName)
            }
            NSLog("ShadowCast: Cast load completed")
        }
    }

    nonisolated func request(_ request: GCKRequest, didFailWithError error: GCKError) {
        let message = "\(error.localizedDescription) [code \(error.code.rawValue)]"
        Task { @MainActor in
            NSLog("ShadowCast: Cast load failed: %@", message)
            lastLoadError = message
            onLoadFailed?()
        }
    }
}

// MARK: - Cast button for SwiftUI

/// The framework's Cast button: handles discovery state animation and
/// presents the device picker dialog on tap.
struct CastButtonView: UIViewRepresentable {
    func makeUIView(context: Context) -> GCKUICastButton {
        let button = GCKUICastButton(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        button.tintColor = .white
        return button
    }

    func updateUIView(_ uiView: GCKUICastButton, context: Context) {
        uiView.tintColor = .white
    }
}
