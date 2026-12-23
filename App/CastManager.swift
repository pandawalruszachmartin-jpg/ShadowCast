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
    /// fix11 drift diagnostics: receiver seconds behind live edge
    /// (liveSeekableRange end - stream position); -1 = unknown.
    @Published private(set) var receiverLagSeconds: Double = -1
    /// fix14: true delay from our own stream clock (now minus
    /// wall time of the frame at the receiver's position).
    /// Dec 22 measurement: clock delay 13 s while the receiver's
    /// self-reported lag read 2.6-4.5 s and 3 drift seeks based
    /// on its bogus live edge changed nothing. -999 = unknown.
    @Published private(set) var trueDelaySeconds: Double = -999
    @Published private(set) var driftSeekCount = 0
    private var lastDriftSeekAt = Date.distantPast
    /// fix17: last loaded stream URL, for emergency reload.
    private var lastStreamURL: URL?
    /// fix18: anchored delay estimator. The receiver's position
    /// epoch changes across reloads/seeks, so absolute true
    /// delay (origin wall vs position) eventually reads garbage
    /// (671 s observed Dec 23 soak, ~22 min in). Instead anchor
    /// an estimate and integrate: delay += wallDelta - posDelta.
    /// Position jumps (seek/reload) re-anchor.
    private var delayEstimate: Double = -999
    private var lastPositionSample: Double = -999
    private var lastSampleAt: Date?
    private var lastLoadAt = Date.distantPast
    private var consecutiveDeepLagTicks = 0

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
        // fix11: do NOT set playPosition. Its default is
        // kGCKInvalidTimeInterval = "default playback position"
        // (live edge area for live streams). We previously set 0,
        // i.e. start of stream/window — a prime suspect for the
        // receiver parking 6-7 s behind and staying there.
        lastStreamURL = streamURL
        let request = remoteMediaClient.loadMedia(mediaInfo, with: loadOptions)
        request.delegate = self
        loadRequest = request
        loadCount += 1
        lastLoadAt = Date()
        consecutiveDeepLagTicks = 0
        receiverLagSeconds = -1
        NSLog("ShadowCast: Cast load requested: %@", streamURL.absoluteString)
        return true
    }

    /// fix11 receiver drift correction, called ~2x/s from
    /// CaptureManager's stats tick while capturing + loaded.
    ///
    /// The Default Media Receiver tends to sit deep behind the
    /// live edge (6-7 s observed smooth on fix10 even on Low, so
    /// it's receiver buffering, not encode). If lag stays >5.5 s
    /// for ~3 s of ticks, seek to ~4 s behind the edge — inside
    /// the smooth 3-4 s target, not the shallow zone that made
    /// fix11 cycle buffer-play-buffer. Max once per 30 s (fix12;
    /// audit showed the 20 s cap already ruled it out as the
    /// ~3 s burst cadence); only while
    /// playing a live stream with a sane seekable range.
    ///
    /// API verified against Google Cast iOS SDK docs 2026-12-21:
    /// GCKRemoteMediaClient.approximateStreamPosition() /
    /// approximateLiveSeekableRangeEnd() / mediaStatus /
    /// playingLiveStream; GCKMediaStatus.liveSeekableRange
    /// (startTime/endTime); GCKMediaSeekOptions interval/relative/
    /// resumeState; seek(with:).
    func tickDriftCorrection(originWallDate: Date?) {
        guard case .playing = state,
              let session = GCKCastContext.sharedInstance().sessionManager.currentCastSession,
              let client = session.remoteMediaClient,
              client.isPlayingLiveStream,
              let range = client.mediaStatus?.liveSeekableRange else {
            receiverLagSeconds = -1
            consecutiveDeepLagTicks = 0
            return
        }
        let position = client.approximateStreamPosition()
        let edge = client.approximateLiveSeekableRangeEnd()
        let lag = edge - position
        guard position.isFinite, edge.isFinite, lag.isFinite,
              lag > -1, lag < 120, range.endTime > range.startTime else {
            receiverLagSeconds = -1
            consecutiveDeepLagTicks = 0
            return
        }
        receiverLagSeconds = max(0, lag)
        // fix14: true delay from our stream clock. Position is
        // stream-timeline seconds incl. the muxer's 1.4 s start
        // offset; content wall = origin + (position - 1.4).
        var trueDelay = -999.0
        if let originWallDate {
            let contentWall = originWallDate.addingTimeInterval(position - 1.4)
            trueDelay = Date().timeIntervalSince(contentWall)
        }
        // fix18: anchored estimator (see delayEstimate). Absolute
        // trueDelay only seeds the anchor when sane (0-30 s).
        let now = Date()
        if delayEstimate <= -999 || lastPositionSample <= -999 {
            delayEstimate = (trueDelay >= 0 && trueDelay <= 30) ? trueDelay : 6.0
        } else if let lastSampleAt {
            let wallDelta = now.timeIntervalSince(lastSampleAt)
            let posDelta = position - lastPositionSample
            if posDelta < -2 || posDelta > wallDelta + 30 {
                // Seek/reload epoch jump: re-anchor if absolute
                // reading is sane, else keep estimate (the seek
                // targeted ~5 s, reload ~6 s).
                if trueDelay >= 0 && trueDelay <= 30 {
                    delayEstimate = trueDelay
                }
            } else if wallDelta > 0 && wallDelta < 120 { // fix19: sparse background ticks still integrate
                delayEstimate += wallDelta - posDelta
                delayEstimate = min(60, max(0, delayEstimate))
            }
        }
        lastPositionSample = position
        lastSampleAt = now
        trueDelaySeconds = delayEstimate
        // Let initial buffering settle after load.
        guard Date().timeIntervalSince(lastLoadAt) > 10 else { return }
        // Drift on true delay when we have it; the receiver's
        // self-reported lag under-reads by ~8 s (Dec 22), so
        // fall back to it only without a stream clock.
        let effectiveLag = delayEstimate > -999 ? delayEstimate : lag
        if effectiveLag > 6.5 {
            consecutiveDeepLagTicks += 1
        } else {
            consecutiveDeepLagTicks = 0
        }
        // fix17: emergency RELOAD, not seek. Dec 23: seeks do not
        // recover a receiver parked 15-22 s deep (4 seeks, still
        // skipping) — its reported seekable range excludes the
        // true live edge, so seeks land inside the parked zone.
        // A fresh load re-runs the live-edge start that works at
        // startup. Above 12 s true delay sustained ~1.5 s, reload
        // (max once per 30 s). Normal drift keeps fix15 seek rules.
        if effectiveLag > 12, consecutiveDeepLagTicks >= 3,
           Date().timeIntervalSince(lastLoadAt) > 30,
           let url = lastStreamURL {
            NSLog("ShadowCast: emergency reload trueDelay %.1fs", effectiveLag)
            driftSeekCount += 1
            _ = load(streamURL: url)
            return
        }
        guard consecutiveDeepLagTicks >= 6,
              Date().timeIntervalSince(lastDriftSeekAt) > 60 else { return }
        // fix15: target 5.0 s true delay, not 3.5. fix14's 3.5 s
        // target made playback bursty again (Dec 22) — same
        // shallow-buffer failure as fix11. The receiver needs
        // ~5 s depth to stay smooth; 5 smooth beats 3.5 bursty
        // and crushes the 13 s uncorrected settle.
        // Seek forward by the excess over the target delay,
        // in position-timeline seconds. Deliberately NOT clamped
        // to the receiver's reported seekable edge: that edge is
        // the bogus number that made fix11-13 seeks no-ops.
        let target = position + (effectiveLag - 5.0)
        guard target > position + 1.0 else { return }
        let options = GCKMediaSeekOptions()
        options.interval = target
        options.relative = false
        options.resumeState = .play
        _ = client.seek(with: options)
        driftSeekCount += 1
        lastDriftSeekAt = Date()
        consecutiveDeepLagTicks = 0
        NSLog("ShadowCast: drift seek trueDelay %.1fs reportedLag %.1fs pos %.1f -> target %.1f (edge %.1f)", trueDelay, lag, position, target, edge)
    }

    /// Stop playback on the TV but keep the session connected, so
    /// restarting mirroring can reload without re-picking the device.
    func stopPlayback() {
        receiverLagSeconds = -1
        consecutiveDeepLagTicks = 0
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
        let message = "\(error.localizedDescription) [code \(error.code)]"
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
