import CoreMedia
import Foundation

/// The encode/mux pipeline (M2): ScreenCaptureKit sample buffers in,
/// HLS segments out.
///
///   video samples ─▶ VideoEncoder ─▶ Annex B H.264 ─┐
///                                                    ├─▶ TSMuxer ─▶ segments
///   audio samples ─▶ AudioEncoder ─▶ AAC-LC frames ─┘        │
///                                              StreamServer serves them
///
/// CaptureManager owns the pipeline, feeds it from the SampleHandler
/// hooks, and points the HTTP server's providers at the muxer.
///
/// Frame-repeat (fix3): ScreenCaptureKit delivers video frames mainly
/// when the screen changes. On a static screen no frames arrive, the
/// encoder emits no keyframes, the muxer can't cut its 1 s segments,
/// the playlist stops advancing, and the receiver buffers forever
/// (observed on-device 2026-12-21: picture appears, lags, then
/// indefinite buffering). A 100 ms timer re-encodes the last pixel
/// buffer at ~10 fps with PTS advanced by wall-clock elapsed time
/// whenever no real frame has arrived for >250 ms, so segments keep
/// cutting and the audio silence-fill timeline keeps advancing too.
/// When real frames flow, the repeat path never fires.
final class StreamPipeline {

    let videoEncoder = VideoEncoder()
    let audioEncoder = AudioEncoder()
    let muxer = TSMuxer(segmentDuration: 1.0)

    private let lock = NSLock()
    private var running = false
    private var firstVideoPTSSeconds: Double?
    private var latestVideoPTSSeconds: Double?

    // Frame-repeat state (lock-protected).
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastRealFramePTSSeconds: Double?
    private var lastRealFrameWallTime: Date?
    private var lastRepeatPTSSeconds: Double = 0
    private var repeatFrameCount = 0
    private var repeatTimer: DispatchSourceTimer?
    private let repeatQueue = DispatchQueue(label: "shadowcast.repeat", qos: .userInitiated)

    init() {
        videoEncoder.onEncodedFrame = { [weak self] frame in
            self?.muxer.appendVideo(frame)
        }
        videoEncoder.onFormatChange = { [weak self] in
            // Rotation: close the segment, flag discontinuity.
            self?.muxer.markDiscontinuity()
        }
        audioEncoder.onEncodedFrame = { [weak self] frame in
            self?.muxer.appendAudio(frame)
        }
    }

    func start(preset: QualityPreset) {
        lock.lock()
        running = true
        firstVideoPTSSeconds = nil
        latestVideoPTSSeconds = nil
        lastPixelBuffer = nil
        lastRealFramePTSSeconds = nil
        lastRealFrameWallTime = nil
        lastRepeatPTSSeconds = 0
        repeatFrameCount = 0
        lock.unlock()
        muxer.reset()
        videoEncoder.configure(preset: preset)
        audioEncoder.configure(preset: preset)
        videoEncoder.start()
        audioEncoder.start()
        startRepeatTimer()
    }

    func stop() {
        lock.lock()
        running = false
        lastPixelBuffer = nil
        lock.unlock()
        stopRepeatTimer()
        videoEncoder.stop()
        audioEncoder.stop()
        muxer.reset()
    }

    // MARK: - Sample input (capture queues)

    func handleVideo(_ sampleBuffer: CMSampleBuffer) {
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        if pts.isFinite {
            lock.lock()
            if firstVideoPTSSeconds == nil { firstVideoPTSSeconds = pts }
            // fix5: 3 s was too eager — ordinary stalls tripped it and
            // each discontinuity makes the receiver rebuffer. Only a
            // true suspension-scale gap (>10 s) earns a discontinuity;
            // smaller gaps just play through as a brief freeze.
            let jumped = latestVideoPTSSeconds.map { pts - $0 > 10.0 } ?? false
            latestVideoPTSSeconds = pts
            if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                // Retain the latest frame for frame-repeat. SCK may
                // reuse its buffers, but holding a reference keeps this
                // one alive and unmodified.
                lastPixelBuffer = pixelBuffer
                lastRealFramePTSSeconds = pts
                lastRealFrameWallTime = Date()
            }
            lock.unlock()
            if jumped { muxer.markDiscontinuity() }
        }
        videoEncoder.encode(sampleBuffer: sampleBuffer)
    }

    func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        audioEncoder.encode(sampleBuffer: sampleBuffer)
    }

    // MARK: - Frame-repeat + silence-fill timer

    private func startRepeatTimer() {
        stopRepeatTimer()
        let timer = DispatchSource.makeTimerSource(queue: repeatQueue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            self?.tickRepeatFrame()
            self?.tickSilenceFill()
        }
        repeatTimer = timer
        timer.resume()
    }

    private func stopRepeatTimer() {
        repeatTimer?.cancel()
        repeatTimer = nil
    }

    /// If no real frame for >250 ms, re-encode the last frame with PTS
    /// advanced by wall-clock time since that frame (same timeline the
    /// SCK timestamps live on, anchored at the real frame so no clock
    /// domain assumptions). ~10 fps repeat cadence.
    private func tickRepeatFrame() {
        let now = Date()
        lock.lock()
        guard running,
              let pixelBuffer = lastPixelBuffer,
              let anchorPTS = lastRealFramePTSSeconds,
              let anchorWall = lastRealFrameWallTime else {
            lock.unlock()
            return
        }
        let elapsed = now.timeIntervalSince(anchorWall)
        guard elapsed > 0.25 else {
            lock.unlock()
            return
        }
        if elapsed > 10.0 {
            // We were suspended (or the stream stalled) for seconds.
            // Emitting a repeat frame at anchorPTS + elapsed would
            // create a multi-second PTS jump: a segment with a huge
            // EXTINF and a burst of silence-fill audio — receiver-
            // hostile. Re-anchor to the latest emitted PTS instead and
            // flag a discontinuity; the timeline stays continuous.
            lastRealFramePTSSeconds = latestVideoPTSSeconds ?? anchorPTS
            lastRealFrameWallTime = now
            lock.unlock()
            muxer.markDiscontinuity()
            NSLog("ShadowCast: frame-repeat re-anchored after %.1fs gap", elapsed)
            return
        }
        let ptsSeconds = anchorPTS + elapsed
        // Monotonic + cadence guard (~10 fps repeats).
        guard ptsSeconds > lastRepeatPTSSeconds + 0.08,
              let latest = latestVideoPTSSeconds, ptsSeconds > latest else {
            lock.unlock()
            return
        }
        lastRepeatPTSSeconds = ptsSeconds
        latestVideoPTSSeconds = ptsSeconds
        repeatFrameCount += 1
        lock.unlock()

        videoEncoder.encode(pixelBuffer: pixelBuffer,
                            pts: CMTime(seconds: ptsSeconds, preferredTimescale: 600))
    }

    /// If audio has fallen behind the video edge (or never started),
    /// encode silence up to near the latest video PTS. Driven by the
    /// repeat timer (10x/s) and CaptureManager's stats timer.
    func tickSilenceFill() {
        lock.lock()
        let isRunning = running
        let first = firstVideoPTSSeconds
        let latest = latestVideoPTSSeconds
        lock.unlock()
        guard isRunning, let first, let latest, latest - first > 0.5 else { return }
        audioEncoder.fillSilence(startSecondsIfNeeded: first, untilSeconds: latest)
    }

    // MARK: - Stats for UI / status JSON

    struct Stats {
        var segmentsProduced = 0
        var segmentsBuffered = 0
        var encodedVideoFrames = 0
        var droppedVideoFrames = 0
        var encodedAudioFrames = 0
        var encodedWidth = 0
        var encodedHeight = 0
        var repeatFrames = 0
        /// Seconds since the muxer last closed a segment; -1 if none yet.
        /// Healthy: always < ~1.5. Growing = segment production stalled.
        var lastSegmentAgeSeconds: Double = -1
        var mediaSequence = 0
        // fix5 diagnostics
        var discontinuityCount = 0
        var lastSegmentDuration: Double = 0
        // fix6 encoder diagnostics
        var encoderMode = "none"
        var encoderResets = 0
        var lastEncodeError: Int32 = 0
    }

    var stats: Stats {
        let video = videoEncoder.stats
        lock.lock()
        let repeats = repeatFrameCount
        lock.unlock()
        return Stats(segmentsProduced: muxer.totalSegmentsProduced,
                     segmentsBuffered: muxer.segmentCount,
                     encodedVideoFrames: video.encoded,
                     droppedVideoFrames: video.dropped,
                     encodedAudioFrames: audioEncoder.encodedFrameCount,
                     encodedWidth: video.width,
                     encodedHeight: video.height,
                     repeatFrames: repeats,
                     lastSegmentAgeSeconds: muxer.lastSegmentAgeSeconds,
                     mediaSequence: muxer.mediaSequence,
                     discontinuityCount: muxer.discontinuityCount,
                     lastSegmentDuration: muxer.lastEXTINF,
                     encoderMode: video.mode,
                     encoderResets: video.resets,
                     lastEncodeError: video.lastError)
    }

    /// JSON fragment (no braces) for StreamServer's /status.
    func statusJSONFragment() -> String {
        let s = stats
        let age = s.lastSegmentAgeSeconds < 0 ? -1 : (s.lastSegmentAgeSeconds * 10).rounded() / 10
        return "\"segmentsProduced\":\(s.segmentsProduced),"
            + "\"segmentsBuffered\":\(s.segmentsBuffered),"
            + "\"mediaSequence\":\(s.mediaSequence),"
            + "\"lastSegmentAgeSeconds\":\(age),"
            + "\"encodedVideoFrames\":\(s.encodedVideoFrames),"
            + "\"droppedVideoFrames\":\(s.droppedVideoFrames),"
            + "\"repeatFrames\":\(s.repeatFrames),"
            + "\"discontinuityCount\":\(s.discontinuityCount),"
            + "\"lastSegmentDuration\":\((s.lastSegmentDuration * 100).rounded() / 100),"
            + "\"encodedAudioFrames\":\(s.encodedAudioFrames),"
            + "\"encoderMode\":\"\(s.encoderMode)\",\"encoderResets\":\(s.encoderResets),"
            + "\"lastEncodeError\":\(s.lastEncodeError)"
    }
}
