import AVFoundation
import Foundation
import UIKit

/// Keeps ShadowCast running while mirroring from the background (fix4).
///
/// Symptom (2026-12-21, v0.2.1): mirroring ran smoothly until Zach went
/// to the Home Screen, then the TV froze. Root cause candidate #1:
/// UIBackgroundModes declares `audio`, but the app never configured or
/// activated an AVAudioSession and never played audio, so iOS had no
/// reason to keep it alive once it left the foreground — suspension
/// stops the frame-repeat timer, the encoder, and the HTTP server, and
/// the receiver starves. (`screen-capture` background mode behavior on
/// iOS 27 is unproven; it evidently isn't sufficient on its own.)
///
/// Fix: while mirroring, run a silent audio loop through an active
/// playback session. Category `.playback` + `.mixWithOthers`, player
/// volume 0 — inaudible, doesn't interrupt or duck the user's music.
/// SCK is configured with `excludesCurrentProcessAudio = true`, so the
/// silent loop is never captured into the stream either.
///
/// Belt-and-braces: a `beginBackgroundTask` assertion (renewed when
/// entering the background; the audio session is the real keepalive),
/// interruption/route-change handling that re-activates and resumes
/// playback, and a didEnterBackground re-assert.
///
/// Threading: start/stop are called on the main actor; notification
/// handlers hop to main. `isActive` / `appStateLabel` are lock-protected
/// so the HTTP server's /status can read them from its network queue.
final class BackgroundKeepAlive {

    private let lock = NSLock()
    private var active = false
    private var appState = "foreground"

    private var player: AVAudioPlayer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var observers: [NSObjectProtocol] = []

    // MARK: - Lifecycle (main thread)

    func start() {
        lock.lock()
        let alreadyActive = active
        active = true
        lock.unlock()
        guard !alreadyActive else { return }

        configureSessionAndPlay()
        beginBackgroundTask()
        installObservers()
        updateAppState()
        NSLog("ShadowCast: background keepalive started (silent audio loop)")
    }

    func stop() {
        lock.lock()
        let wasActive = active
        active = false
        lock.unlock()
        guard wasActive else { return }

        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
        player?.stop()
        player = nil
        endBackgroundTask()
        // Release the session so other apps get their audio behavior
        // back exactly as it was.
        try? AVAudioSession.sharedInstance().setActive(
            false, options: [.notifyOthersOnDeactivation])
        NSLog("ShadowCast: background keepalive stopped")
    }

    // MARK: - Audio session + silent loop

    private func configureSessionAndPlay() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            NSLog("ShadowCast: audio session activation failed: %@",
                  error.localizedDescription)
        }

        if player == nil {
            player = try? AVAudioPlayer(data: Self.silentWAVData())
            player?.numberOfLoops = -1
            player?.volume = 0
            player?.prepareToPlay()
        }
        if player?.isPlaying != true {
            player?.play()
        }
    }

    /// 1 second of 44.1 kHz 16-bit mono silence as a WAV file, built in
    /// code so no audio asset needs to ship in the bundle.
    private static func silentWAVData() -> Data {
        let sampleRate: UInt32 = 44_100
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let frameCount: UInt32 = sampleRate // 1 second
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = frameCount * UInt32(blockAlign)

        var data = Data()
        func appendString(_ string: String) { data.append(contentsOf: Array(string.utf8)) }
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }

        appendString("RIFF")
        append32(36 + dataSize)
        appendString("WAVE")
        appendString("fmt ")
        append32(16)                 // PCM fmt chunk size
        append16(1)                  // PCM
        append16(channels)
        append32(sampleRate)
        append32(byteRate)
        append16(blockAlign)
        append16(bitsPerSample)
        appendString("data")
        append32(dataSize)
        data.append(Data(count: Int(dataSize))) // all-zero samples
        return data
    }

    // MARK: - Background task assertion

    private func beginBackgroundTask() {
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "ShadowCast mirroring") { [weak self] in
            // Expiration: the audio session is the real keepalive;
            // just release the assertion cleanly.
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    // MARK: - Notifications

    private func installObservers() {
        let center = NotificationCenter.default

        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main) { [weak self] _ in
            guard let self, self.isActive else { return }
            self.setAppState("background")
            // Re-assert everything at the exact moment suspension
            // becomes possible.
            self.configureSessionAndPlay()
            self.beginBackgroundTask()
            NSLog("ShadowCast: entered background, keepalive re-asserted")
        })

        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main) { [weak self] _ in
            guard let self, self.isActive else { return }
            self.setAppState("foreground")
            self.configureSessionAndPlay()
        })

        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main) { [weak self] notification in
            guard let self, self.isActive,
                  let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType)
            else { return }
            if type == .ended {
                // Resume regardless of shouldResume: we're inaudible
                // and mixed, and staying alive is the whole point.
                self.configureSessionAndPlay()
                NSLog("ShadowCast: audio interruption ended, keepalive resumed")
            }
        })

        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            guard let self, self.isActive else { return }
            if self.player?.isPlaying != true {
                self.configureSessionAndPlay()
            }
        })
    }

    // MARK: - Diagnostics (any thread)

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    var appStateLabel: String {
        lock.lock()
        defer { lock.unlock() }
        return appState
    }

    private func setAppState(_ value: String) {
        lock.lock()
        appState = value
        lock.unlock()
    }

    private func updateAppState() {
        switch UIApplication.shared.applicationState {
        case .active: setAppState("foreground")
        case .inactive: setAppState("inactive")
        case .background: setAppState("background")
        @unknown default: setAppState("unknown")
        }
    }

    /// JSON fragment (no braces) for StreamServer's /status.
    func statusJSONFragment() -> String {
        "\"keepAliveActive\":\(isActive),\"appState\":\"\(appStateLabel)\""
    }
}
