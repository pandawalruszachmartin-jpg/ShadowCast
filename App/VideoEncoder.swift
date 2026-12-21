import CoreMedia
import Foundation
import VideoToolbox

/// H.264 hardware encoder (M2).
///
/// Interface is fixed now so CaptureManager can be wired against it;
/// the VideoToolbox session itself lands in M2.
///
/// M2 implementation plan:
///   - VTCompressionSessionCreate with kCMVideoCodecType_H264,
///     output size = source frame fit into preset bounding box (even dims)
///   - Properties: RealTime = true, ProfileLevel = H264 High AutoLevel,
///     AverageBitRate = preset.videoBitrate, ExpectedFrameRate = 30,
///     MaxKeyFrameInterval = 30 (1 s, aligned to HLS segment boundaries),
///     AllowFrameReordering = false (no B-frames: latency + simple decode)
///   - Force a keyframe at each segment boundary via
///     kVTEncodeFrameOptionKey_ForceKeyFrame
///   - On rotation / size change: finish the current segment, recreate the
///     session at the new size, mark a playlist discontinuity
///   - Extract SPS/PPS from the format description for the TS muxer;
///     convert AVCC length-prefixed NAL units to Annex B start codes
///   - Drop frames when the encoder falls behind — never queue
final class VideoEncoder {

    /// One encoded access unit, ready for the TS muxer.
    struct EncodedFrame {
        /// Annex B H.264 data (start codes included).
        let data: Data
        let presentationTime: CMTime
        let isKeyframe: Bool
        /// SPS/PPS, present on keyframes (and whenever they change).
        let parameterSets: Data?
    }

    private let lock = NSLock()
    private var preset: QualityPreset = .balanced
    private var encodedCount = 0
    private var droppedCount = 0

    /// Called on the encoder's callback queue for each encoded frame.
    var onEncodedFrame: ((EncodedFrame) -> Void)?

    func configure(preset: QualityPreset) {
        lock.lock()
        self.preset = preset
        lock.unlock()
        // TODO(M2): (re)create the VTCompressionSession for this preset.
    }

    /// Feed one captured frame. Called on the video sample queue.
    func encode(sampleBuffer: CMSampleBuffer) {
        // TODO(M2): VTCompressionSessionEncodeFrame with the pixel buffer
        // from CMSampleBufferGetImageBuffer, throttled to preset fps.
        lock.lock()
        droppedCount += 1
        lock.unlock()
        _ = sampleBuffer
    }

    func reset() {
        lock.lock()
        encodedCount = 0
        droppedCount = 0
        lock.unlock()
        // TODO(M2): VTCompressionSessionCompleteFrames + Invalidate.
    }

    var stats: (encoded: Int, dropped: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (encodedCount, droppedCount)
    }
}
