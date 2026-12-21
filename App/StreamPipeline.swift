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
/// hooks, and points the HTTP server's providers at the muxer. The
/// pipeline also tracks the latest video PTS so the stats timer can
/// drive audio silence-fill (keeps an audio track alive even when no
/// app audio is flowing).
final class StreamPipeline {

    let videoEncoder = VideoEncoder()
    let audioEncoder = AudioEncoder()
    let muxer = TSMuxer(segmentDuration: 1.0)

    private let lock = NSLock()
    private var running = false
    private var firstVideoPTSSeconds: Double?
    private var latestVideoPTSSeconds: Double?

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
        lock.unlock()
        muxer.reset()
        videoEncoder.configure(preset: preset)
        audioEncoder.configure(preset: preset)
        videoEncoder.start()
        audioEncoder.start()
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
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
            latestVideoPTSSeconds = pts
            lock.unlock()
        }
        videoEncoder.encode(sampleBuffer: sampleBuffer)
    }

    func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        audioEncoder.encode(sampleBuffer: sampleBuffer)
    }

    /// Called ~2x/second from CaptureManager's stats timer: if audio
    /// has fallen behind the video edge (or never started), encode
    /// silence up to near the latest video PTS.
    func tickSilenceFill() {
        lock.lock()
        let isRunning = running
        let first = firstVideoPTSSeconds
        let latest = latestVideoPTSSeconds
        lock.unlock()
        guard isRunning, let first, let latest, latest - first > 0.5 else { return }
        audioEncoder.fillSilence(startSecondsIfNeeded: first, untilSeconds: latest)
    }

    // MARK: - Stats for UI

    struct Stats {
        var segmentsProduced = 0
        var segmentsBuffered = 0
        var encodedVideoFrames = 0
        var droppedVideoFrames = 0
        var encodedAudioFrames = 0
        var encodedWidth = 0
        var encodedHeight = 0
    }

    var stats: Stats {
        let video = videoEncoder.stats
        return Stats(segmentsProduced: muxer.totalSegmentsProduced,
                     segmentsBuffered: muxer.segmentCount,
                     encodedVideoFrames: video.encoded,
                     droppedVideoFrames: video.dropped,
                     encodedAudioFrames: audioEncoder.encodedFrameCount,
                     encodedWidth: video.width,
                     encodedHeight: video.height)
    }
}
