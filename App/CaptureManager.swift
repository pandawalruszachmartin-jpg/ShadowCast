import Combine
import CoreMedia
import Foundation
import UIKit

#if canImport(ScreenCaptureKit)
import ScreenCaptureKit
#endif

/// Owns the mirroring session: ScreenCaptureKit capture (iOS 27), the
/// encode/mux pipeline (M2), the local HLS stream server, and Cast
/// playback control (M3).
///
/// Everything ScreenCaptureKit-specific is wrapped in
/// `#if canImport(ScreenCaptureKit)` because the iOS Simulator SDK may omit
/// the framework. On a device SDK (what CI builds against) the real code
/// compiles; in the Simulator the app still builds and shows a clear
/// "unavailable" state instead of failing to compile.
@MainActor
final class CaptureManager: NSObject, ObservableObject {

    enum State: Equatable {
        case idle
        case presentingPicker
        case capturing
        case stopping
        case failed(String)

        var label: String {
            switch self {
            case .idle: return "Idle"
            case .presentingPicker: return "Waiting for system picker…"
            case .capturing: return "Capturing"
            case .stopping: return "Stopping…"
            case .failed(let message): return "Failed: \(message)"
            }
        }
    }

    struct Stats: Equatable {
        var videoFrames: Int = 0
        var audioBuffers: Int = 0
        var microphoneBuffers: Int = 0
        var framesPerSecond: Double = 0
        var frameWidth: Int = 0
        var frameHeight: Int = 0
        var startedAt: Date?
        // M2 pipeline stats
        var segmentsProduced: Int = 0
        var segmentsBuffered: Int = 0
        var encodedVideoFrames: Int = 0
        var encodedAudioFrames: Int = 0
        var encodedWidth: Int = 0
        var encodedHeight: Int = 0
        var repeatFrames: Int = 0
        var lastSegmentAgeSeconds: Double = -1
        var mediaSequence: Int = 0
        // fix4 background diagnostics
        var appState: String = "foreground"
        var keepAliveActive: Bool = false
        var lastStreamError: String?
        // fix5 diagnostics
        var segmentRatePerSecond: Double = 0
        var audioBuffersPerSecond: Double = 0
        var discontinuityCount: Int = 0
        var lastSegmentDuration: Double = 0
        var castLoadCount: Int = 0
        var lastCastError: String?
        var keepAlivePlaying: Bool = false
        // fix6 encoder diagnostics
        var encoderMode: String = "none"
        var encoderResets: Int = 0
        var lastEncodeError: Int32 = 0
        // fix7 orientation diagnostics
        var orientationRawValue: Int = -1
        var orientationLabel: String = "unknown"
        var orientationSource: String = "none"
        var gravityX: Double = 0
        var gravityY: Double = 0
        var contentRectLabel: String = "—"
        var appliedRotation: String = "none"
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var stats = Stats()
    @Published var preset: QualityPreset = .balanced
    /// fix8 manual orientation escape hatch (Auto/Portrait/Landscape).
    @Published var orientationOverride: StreamPipeline.OrientationOverride = .auto {
        didSet { pipeline.setOrientationOverride(orientationOverride) }
    }

    let streamServer = StreamServer()
    let castManager = CastManager()
    let pipeline = StreamPipeline()
    /// Silent-audio background keepalive (fix4): without it iOS can
    /// suspend the app on the Home Screen despite the declared
    /// `audio` background mode, freezing the stream.
    let keepAlive = BackgroundKeepAlive()
    /// fix8: CoreMotion gravity + UIDevice orientation signals
    /// (videoOrientation attachment is absent on iOS 27.2.1).
    let orientationTracker = OrientationTracker()
    /// Lock-protected last SCStream error, readable from the HTTP
    /// server queue for /status.
    let diagnostics = StreamDiagnostics()

    /// True once we've told the Chromecast to load this mirroring
    /// session's stream; reset on stop, on session end, and if the
    /// load request fails (so the stats timer retries).
    private var castLoadSent = false
    /// fix5: earliest time a failed Cast load may be retried. Without
    /// backoff, onLoadFailed + the 0.5 s stats tick = reload loop,
    /// and every reload restarts receiver playback (picture jumps).
    private var castRetryAfter = Date.distantPast
    /// fix9: aspect class (landscape?) of the stream as last loaded
    /// on the receiver. The Default Media Receiver locks its display
    /// aspect from the initial load: encoder switching to landscape
    /// dims (1920×886 on High, confirmed on-device) still displayed
    /// smashed into the portrait pillarbox. On aspect-class change
    /// we reload the same URL so the receiver re-reads resolution.
    private var castLoadedLandscape: Bool?
    private var lastCastLoadAt = Date.distantPast
    private var lastRateSegments = 0
    private var lastRateAudioBuffers = 0

    /// Thread-safe counters written from ScreenCaptureKit's sample queues.
    private let counter = SampleCounter()
    private var statsTimer: Timer?
    private var lastFPSCount = 0
    private var lastFPSTime = Date()

    #if canImport(ScreenCaptureKit)
    private var stream: SCStream?
    private var sampleHandler: SampleHandler?
    #endif

    var isCapturing: Bool { state == .capturing }
    var isBusy: Bool { state == .presentingPicker || state == .stopping }

    override init() {
        super.init()
        // HTTP server pulls playlist/segments from the muxer. Set once;
        // providers are called on the server's network queue and the
        // muxer is internally locked.
        pipeline.orientationTracker = orientationTracker
        let muxer = pipeline.muxer
        streamServer.playlistProvider = { muxer.playlist() }
        streamServer.segmentProvider = { muxer.segment(sequence: $0) }
        let pipeline = self.pipeline
        let keepAlive = self.keepAlive
        let diagnostics = self.diagnostics
        streamServer.statusProvider = {
            pipeline.statusJSONFragment() + ","
                + keepAlive.statusJSONFragment() + ","
                + diagnostics.statusJSONFragment()
        }
        castManager.onLoadFailed = { [weak self] in
            Task { @MainActor in
                self?.castLoadSent = false
                self?.castRetryAfter = Date().addingTimeInterval(10)
            }
        }
    }

    // MARK: - Public control

    /// Start mirroring: bring the stream server up, then present the system
    /// content-sharing picker for full-display capture.
    func startMirroring() {
        guard state == .idle || isFailed else { return }
        counter.reset()
        stats = Stats()
        castLoadSent = false
        castRetryAfter = .distantPast
        castLoadedLandscape = nil
        lastRateSegments = 0
        lastRateAudioBuffers = 0
        diagnostics.clear()
        // fix5: keepalive starts when capture actually starts (see
        // startStream), NOT before the picker — activating the audio
        // session during picker/SCK setup is a suspect in the v0.2.2
        // foreground regression.
        pipeline.start(preset: preset)
        orientationTracker.start()
        streamServer.start()
        presentPicker()
    }

    /// Stop capture and shut the stream server down.
    func stopMirroring() {
        guard state == .capturing || state == .presentingPicker else { return }
        state = .stopping
        stopStatsTimer()
        #if canImport(ScreenCaptureKit)
        let streamToStop = stream
        stream = nil
        sampleHandler = nil
        SCContentSharingPicker.shared.remove(self)
        SCContentSharingPicker.shared.isActive = false
        Task {
            if let streamToStop {
                try? await streamToStop.stopCapture()
            }
            pipeline.stop()
            orientationTracker.stop()
            streamServer.stop()
            castManager.stopPlayback()
            keepAlive.stop()
            castLoadSent = false
            state = .idle
        }
        #else
        pipeline.stop()
        orientationTracker.stop()
        streamServer.stop()
        castManager.stopPlayback()
        keepAlive.stop()
        castLoadSent = false
        state = .idle
        #endif
    }

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    // MARK: - Picker

    private func presentPicker() {
        #if canImport(ScreenCaptureKit)
        guard #available(iOS 27, *) else {
            state = .failed("ScreenCaptureKit requires iOS 27.")
            pipeline.stop()
            orientationTracker.stop()
            streamServer.stop()
            keepAlive.stop()
            return
        }
        let picker = SCContentSharingPicker.shared
        guard picker.isAvailable else {
            state = .failed("Screen capture is not available on this device.")
            pipeline.stop()
            orientationTracker.stop()
            streamServer.stop()
            keepAlive.stop()
            return
        }
        var config = SCContentSharingPickerConfiguration()
        // Let the user decide about the microphone in the system sheet.
        // Camera overlay is not supported for full-display capture.
        config.showsMicrophoneControl = true
        picker.defaultConfiguration = config
        picker.add(self)
        picker.isActive = true
        state = .presentingPicker
        picker.present()
        #else
        state = .failed("ScreenCaptureKit is not in this build (Simulator SDK?). Run on a real iPhone.")
        pipeline.stop()
        streamServer.stop()
        #endif
    }

    // MARK: - Stream lifecycle

    #if canImport(ScreenCaptureKit)
    @available(iOS 27, *)
    private func startStream(filter: SCContentFilter) {
        // Tear down any previous stream before starting a new one.
        let previous = stream
        stream = nil
        sampleHandler = nil

        let config = SCStreamConfiguration()
        // Capture at native resolution in M1 (width/height default to the
        // captured content's size on iOS). The encoder stage (M2) fits
        // frames into the preset bounding box. Deliberately NOT setting
        // minimumFrameInterval / pixelFormat / queueDepth / captureMicrophone:
        // those are macOS-only properties and would not compile for iOS.
        config.capturesAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true

        let handler = SampleHandler(counter: counter)
        let pipeline = self.pipeline
        handler.onVideoSample = { pipeline.handleVideo($0, frameInfo: $1) }
        handler.onAudioSample = { pipeline.handleAudio($0) }
        handler.onStreamStopped = { [weak self] error in
            Task { @MainActor in
                self?.handleStreamStopped(error)
            }
        }
        let newStream = SCStream(filter: filter, configuration: config, delegate: handler)
        do {
            try newStream.addStreamOutput(
                handler, type: .screen,
                sampleHandlerQueue: DispatchQueue(label: "shadowcast.video", qos: .userInteractive))
            try newStream.addStreamOutput(
                handler, type: .audio,
                sampleHandlerQueue: DispatchQueue(label: "shadowcast.audio", qos: .userInteractive))
            if filter.isMicrophoneEnabled {
                try newStream.addStreamOutput(
                    handler, type: .microphone,
                    sampleHandlerQueue: DispatchQueue(label: "shadowcast.mic", qos: .userInteractive))
            }
        } catch {
            state = .failed("Could not attach stream outputs: \(error.localizedDescription)")
            pipeline.stop()
            orientationTracker.stop()
            streamServer.stop()
            keepAlive.stop()
            return
        }

        stream = newStream
        sampleHandler = handler
        stats.startedAt = Date()
        lastFPSCount = 0
        lastFPSTime = Date()
        startStatsTimer()

        Task {
            if let previous {
                try? await previous.stopCapture()
            }
            do {
                try await newStream.startCapture()
                state = .capturing
                // Capture is live; now the silent-audio keepalive can
                // start without disturbing picker/SCK setup (fix5).
                keepAlive.start()
                // Cast load happens from the stats timer once segments
                // are flowing and a session is connected (either order).
            } catch {
                // A missing-entitlements error here (SCStreamError -3803)
                // would mean free-team signing stripped
                // com.apple.developer.screen-recording. See README.
                state = .failed("Capture failed to start: \(error.localizedDescription)")
                stopStatsTimer()
                pipeline.stop()
                orientationTracker.stop()
                streamServer.stop()
                keepAlive.stop()
            }
        }
    }
    #endif

    /// SCStream stopped on its own (fix4: previously only logged, so a
    /// Home Screen stream death looked like a mysterious freeze).
    /// We deliberately do NOT auto-re-present the picker: if the user
    /// stopped sharing from system UI, fighting them is wrong, and the
    /// picker can't be presented from the background anyway. Instead:
    /// record the error for UI + /status, and leave the pipeline
    /// running — frame-repeat keeps segments flowing so the TV holds
    /// the last frame instead of buffering, and Stop stays available.
    private func handleStreamStopped(_ error: Error) {
        diagnostics.recordStreamError(error)
        NSLog("ShadowCast: SCStream stopped unexpectedly: %@",
              error.localizedDescription)
        refreshStats()
    }

    // MARK: - Stats polling

    private func startStatsTimer() {
        stopStatsTimer()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshStats()
            }
        }
    }

    private func stopStatsTimer() {
        statsTimer?.invalidate()
        statsTimer = nil
    }

    private func refreshStats() {
        let snap = counter.snapshot()
        let now = Date()
        let elapsed = now.timeIntervalSince(lastFPSTime)
        if elapsed >= 0.9 {
            stats.framesPerSecond = Double(snap.videoFrames - lastFPSCount) / elapsed
            lastFPSCount = snap.videoFrames
            // fix5 rates: healthy segment rate ~1.0/s; audio buffers
            // steady (SCK cadence) rather than bursty/zero.
            let produced = pipeline.stats.segmentsProduced
            stats.segmentRatePerSecond = Double(produced - lastRateSegments) / elapsed
            lastRateSegments = produced
            stats.audioBuffersPerSecond = Double(snap.audioBuffers - lastRateAudioBuffers) / elapsed
            lastRateAudioBuffers = snap.audioBuffers
            lastFPSTime = now
        }
        stats.videoFrames = snap.videoFrames
        stats.audioBuffers = snap.audioBuffers
        stats.microphoneBuffers = snap.microphoneBuffers
        stats.frameWidth = snap.frameWidth
        stats.frameHeight = snap.frameHeight

        let pipelineStats = pipeline.stats
        stats.segmentsProduced = pipelineStats.segmentsProduced
        stats.segmentsBuffered = pipelineStats.segmentsBuffered
        stats.encodedVideoFrames = pipelineStats.encodedVideoFrames
        stats.encodedAudioFrames = pipelineStats.encodedAudioFrames
        stats.encodedWidth = pipelineStats.encodedWidth
        stats.encodedHeight = pipelineStats.encodedHeight
        stats.repeatFrames = pipelineStats.repeatFrames
        stats.lastSegmentAgeSeconds = pipelineStats.lastSegmentAgeSeconds
        stats.mediaSequence = pipelineStats.mediaSequence
        stats.appState = keepAlive.appStateLabel
        stats.keepAliveActive = keepAlive.isActive
        stats.keepAlivePlaying = keepAlive.isPlayerPlaying
        stats.lastStreamError = diagnostics.lastStreamError
        stats.discontinuityCount = pipelineStats.discontinuityCount
        stats.lastSegmentDuration = pipelineStats.lastSegmentDuration
        stats.encoderMode = pipelineStats.encoderMode
        stats.encoderResets = pipelineStats.encoderResets
        stats.lastEncodeError = pipelineStats.lastEncodeError
        stats.orientationRawValue = pipelineStats.orientationRawValue
        stats.orientationLabel = pipelineStats.orientationLabel
        stats.orientationSource = pipelineStats.orientationSource
        stats.gravityX = pipelineStats.gravityX
        stats.gravityY = pipelineStats.gravityY
        stats.contentRectLabel = pipelineStats.contentRectLabel
        stats.appliedRotation = pipelineStats.appliedRotation
        stats.castLoadCount = castManager.loadCount
        stats.lastCastError = castManager.lastLoadError
        diagnostics.recordCast(loadCount: castManager.loadCount,
                               lastError: castManager.lastLoadError,
                               segmentRate: stats.segmentRatePerSecond,
                               audioBuffersPerSecond: stats.audioBuffersPerSecond)

        if state == .capturing {
            keepAlive.ensurePlaying()
        }
        pipeline.tickSilenceFill()
        maybeLoadCast()
    }

    /// Forgiving Cast flow, checked ~2x/second while capturing: once a
    /// Cast session is connected AND at least 2 segments are buffered
    /// AND we know our LAN stream URL, tell the TV to load it. Covers
    /// both orders (Cast first or mirroring first). If the session
    /// drops, castLoadSent resets so a reconnect reloads.
    private func maybeLoadCast() {
        guard state == .capturing else { return }
        if !castManager.isConnected {
            castLoadSent = false
            castLoadedLandscape = nil
            return
        }
        // fix9 aspect-change reload: encoded dims are the ground
        // truth for what segments now contain. If the aspect class
        // flipped since the receiver loaded, force a fresh load
        // (same URL) after a short delay so at least one segment at
        // the new dims + discontinuity is in the playlist. Debounce:
        // at most one reload per 5 s (rapid flipping settles first);
        // castRetryAfter doubles as the delay gate, and the existing
        // onLoadFailed backoff (10 s) still applies on failure.
        let encW = pipeline.stats.encodedWidth
        let encH = pipeline.stats.encodedHeight
        if castLoadSent, encW > 0, encH > 0,
           let loadedLandscape = castLoadedLandscape,
           (encW > encH) != loadedLandscape {
            castLoadSent = false
            let earliest = max(Date().addingTimeInterval(2),
                               lastCastLoadAt.addingTimeInterval(5))
            if earliest > castRetryAfter { castRetryAfter = earliest }
            NSLog("ShadowCast: aspect class changed (encoded %dx%d), reloading Cast",
                  encW, encH)
        }
        guard !castLoadSent,
              Date() >= castRetryAfter,
              pipeline.muxer.segmentCount >= 5,
              let url = streamServer.streamURL else { return }
        if castManager.load(streamURL: url) {
            castLoadSent = true
            lastCastLoadAt = Date()
            if encW > 0, encH > 0 {
                castLoadedLandscape = encW > encH
            }
        }
    }
}

// MARK: - Picker observer

#if canImport(ScreenCaptureKit)
extension CaptureManager: SCContentSharingPickerObserver {
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker,
                              didUpdateWith filter: SCContentFilter,
                              for stream: SCStream?) {
        Task { @MainActor in
            if #available(iOS 27, *) {
                startStream(filter: filter)
            }
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker,
                              didCancelFor stream: SCStream?) {
        Task { @MainActor in
            // Only treat cancel as "back to idle" if we never started.
            if state == .presentingPicker {
                state = .idle
                pipeline.stop()
                orientationTracker.stop()
                streamServer.stop()
                keepAlive.stop()
            }
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in
            state = .failed("Picker failed to start: \(error.localizedDescription)")
            pipeline.stop()
            orientationTracker.stop()
            streamServer.stop()
            keepAlive.stop()
        }
    }
}
#endif

// MARK: - Sample counting (thread-safe)

/// Lock-protected counters. ScreenCaptureKit delivers sample buffers on
/// background queues; the UI polls snapshots on the main actor.
final class SampleCounter {
    struct Snapshot {
        var videoFrames = 0
        var audioBuffers = 0
        var microphoneBuffers = 0
        var frameWidth = 0
        var frameHeight = 0
    }

    private let lock = NSLock()
    private var value = Snapshot()

    func reset() {
        lock.lock()
        value = Snapshot()
        lock.unlock()
    }

    func recordVideo(width: Int, height: Int) {
        lock.lock()
        value.videoFrames += 1
        value.frameWidth = width
        value.frameHeight = height
        lock.unlock()
    }

    func recordAudio() {
        lock.lock()
        value.audioBuffers += 1
        lock.unlock()
    }

    func recordMicrophone() {
        lock.lock()
        value.microphoneBuffers += 1
        lock.unlock()
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

// MARK: - Stream diagnostics (thread-safe)

/// Last SCStream error, written from the stream delegate queue / main
/// actor, read by the stats UI and the HTTP server's /status.
final class StreamDiagnostics {
    private let lock = NSLock()
    private var errorText: String?
    private var stoppedCount = 0
    // fix5: mirrored from main actor for /status
    private var castLoadCount = 0
    private var castErrorText: String?
    private var segmentRate: Double = 0
    private var audioBuffersPerSecond: Double = 0

    func recordCast(loadCount: Int, lastError: String?,
                    segmentRate: Double, audioBuffersPerSecond: Double) {
        lock.lock()
        castLoadCount = loadCount
        castErrorText = lastError
        self.segmentRate = segmentRate
        self.audioBuffersPerSecond = audioBuffersPerSecond
        lock.unlock()
    }

    func recordStreamError(_ error: Error) {
        lock.lock()
        let nsError = error as NSError
        errorText = "\(error.localizedDescription) [\(nsError.domain) \(nsError.code)]"
        stoppedCount += 1
        lock.unlock()
    }

    func clear() {
        lock.lock()
        errorText = nil
        stoppedCount = 0
        castLoadCount = 0
        castErrorText = nil
        segmentRate = 0
        audioBuffersPerSecond = 0
        lock.unlock()
    }

    var lastStreamError: String? {
        lock.lock()
        defer { lock.unlock() }
        return errorText
    }

    func statusJSONFragment() -> String {
        lock.lock()
        let text = errorText
        let count = stoppedCount
        let loads = castLoadCount
        let castError = castErrorText
        let rate = segmentRate
        let audioRate = audioBuffersPerSecond
        lock.unlock()
        func esc(_ value: String?) -> String {
            (value ?? "")
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
        }
        return "\"streamStoppedCount\":\(count),\"lastStreamError\":\"\(esc(text))\","
            + "\"castLoadCount\":\(loads),\"lastCastError\":\"\(esc(castError))\","
            + "\"segmentRatePerSecond\":\((rate * 100).rounded() / 100),"
            + "\"audioBuffersPerSecond\":\((audioRate * 10).rounded() / 10)"
    }
}

// MARK: - ScreenCaptureKit sample handler

#if canImport(ScreenCaptureKit)
/// Receives sample buffers from SCStream, counts them for the stats UI,
/// and forwards video/audio buffers into the encode pipeline (M2).
final class SampleHandler: NSObject, SCStreamOutput, SCStreamDelegate {
    private let counter: SampleCounter

    /// Called on the video sample queue for each screen frame,
    /// with extracted frame-info attachments (fix8).
    var onVideoSample: ((CMSampleBuffer, StreamPipeline.FrameInfo) -> Void)?
    /// Called on the audio sample queue for each app-audio buffer.
    var onAudioSample: ((CMSampleBuffer) -> Void)?
    /// Called when SCStream stops on its own (error, user stop via
    /// system UI, content removed, ...). fix4: surfaced, not just logged.
    var onStreamStopped: ((Error) -> Void)?

    init(counter: SampleCounter) {
        self.counter = counter
        super.init()
    }

    func stream(_ stream: SCStream,
                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of outputType: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch outputType {
        case .screen:
            var width = 0
            var height = 0
            if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                width = CVPixelBufferGetWidth(pixelBuffer)
                height = CVPixelBufferGetHeight(pixelBuffer)
            }
            counter.recordVideo(width: width, height: height)
            onVideoSample?(sampleBuffer, Self.frameInfo(from: sampleBuffer))
        case .audio:
            counter.recordAudio()
            onAudioSample?(sampleBuffer)
        case .microphone:
            counter.recordMicrophone()
        @unknown default:
            break
        }
    }

    /// fix7/fix8: extract frame-info attachments defensively.
    /// videoOrientation proved absent on iOS 27.2.1 full-display
    /// capture (raw -1 sideways); contentRect/screenRect aspect is
    /// the fallback attachment signal, dimensions surfaced in
    /// stats either way.
    private static func frameInfo(from sampleBuffer: CMSampleBuffer)
        -> StreamPipeline.FrameInfo {
        var info = StreamPipeline.FrameInfo()
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let first = attachments.first else {
            return info
        }
        if let value = first[.videoOrientation] {
            if let number = value as? NSNumber {
                info.orientationRawValue = number.intValue
            } else if let int = value as? Int {
                info.orientationRawValue = int
            } else if let string = value as? String, let int = Int(string) {
                info.orientationRawValue = int
            }
        }
        if let rect = rectValue(first[.contentRect]) {
            info.contentRectWidth = Double(rect.width)
            info.contentRectHeight = Double(rect.height)
        }
        if let rect = rectValue(first[.screenRect]) {
            info.screenRectWidth = Double(rect.width)
            info.screenRectHeight = Double(rect.height)
        }
        return info
    }

    private static func rectValue(_ value: Any?) -> CGRect? {
        guard let value else { return nil }
        if let rect = value as? CGRect { return rect }
        if let nsValue = value as? NSValue { return nsValue.cgRectValue }
        return nil
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("ShadowCast: SCStream stopped with error: %@", error.localizedDescription)
        onStreamStopped?(error)
    }
}
#endif
