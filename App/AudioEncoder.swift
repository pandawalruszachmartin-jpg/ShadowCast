import CoreMedia
import Foundation

/// AAC-LC audio encoder (M2).
///
/// Input: app-audio PCM sample buffers from ScreenCaptureKit
/// (configured for 48 kHz stereo in CaptureManager).
/// Output: AAC-LC frames at the preset audio bitrate, timestamped on the
/// same host-clock timeline as video so the TS muxer can interleave them.
///
/// M2 implementation plan:
///   - AudioConverter (AudioToolbox) PCM → AAC-LC, or AVAudioConverter
///     if it proves simpler to drive from sample buffers
///   - Handle whatever PCM format actually arrives (float32 interleaved
///     is expected; verify on device) and resample if it isn't 48 kHz
///   - Silence-fill gaps so the audio track never stalls the muxer
///     (a missing audio track is how HLS players decide to buffer forever)
///   - Watch for the reported iOS 27 caveat: some call-app audio may
///     arrive as silent PCM; music/app audio reportedly works
final class AudioEncoder {

    struct EncodedFrame {
        /// Raw AAC frame (ADTS header added by the muxer if needed).
        let data: Data
        let presentationTime: CMTime
    }

    private let lock = NSLock()
    private var preset: QualityPreset = .balanced
    private var encodedCount = 0

    /// Called on the audio sample queue for each encoded frame.
    var onEncodedFrame: ((EncodedFrame) -> Void)?

    func configure(preset: QualityPreset) {
        lock.lock()
        self.preset = preset
        lock.unlock()
        // TODO(M2): create the AudioConverter for AAC-LC output.
    }

    /// Feed one captured audio buffer. Called on the audio sample queue.
    func encode(sampleBuffer: CMSampleBuffer) {
        // TODO(M2): convert PCM → AAC, emit via onEncodedFrame.
        _ = sampleBuffer
    }

    func reset() {
        lock.lock()
        encodedCount = 0
        lock.unlock()
        // TODO(M2): dispose the converter.
    }

    var encodedFrameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return encodedCount
    }
}
