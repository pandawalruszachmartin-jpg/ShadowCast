import CoreMedia
import Foundation

/// MPEG-TS muxer + HLS segmenter (M2).
///
/// Hand-written on purpose: HLS-TS is the most compatible flavor for Cast
/// receivers (proven in M0), and a minimal TS writer (PAT/PMT/PES, PCR,
/// 90 kHz timestamps) is small, dependency-free, and unit-testable
/// off-device against ffprobe/VLC. No FFmpeg in the app.
///
/// M2 implementation plan:
///   - Accept encoded video/audio frames with host-clock timestamps,
///     normalize to stream start, convert to 90 kHz TS time
///   - Cut a segment every 1 s on a video keyframe; keep a ring buffer
///     of the last ~6 segments in memory
///   - Generate the live playlist (TARGETDURATION, MEDIA-SEQUENCE,
///     INDEPENDENT-SEGMENTS, PROGRAM-DATE-TIME, DISCONTINUITY on
///     rotation/encoder restart)
///   - Serve playlist()/segment(sequence:) to StreamServer
///
/// Thread safety: appends arrive on encoder queues, reads on the HTTP
/// server queue. Everything is behind one lock; segments are immutable
/// Data once cut.
final class TSMuxer {

    struct Segment {
        let sequence: Int
        let data: Data
        let duration: Double
    }

    /// Segment length target. 1 s for the MVP; 0.5 s is a latency
    /// experiment once we know how the receiver's buffer behaves
    /// (M0 measured ~6 s end-to-end with 1 s segments).
    let segmentDuration: Double

    private let lock = NSLock()
    private var segments: [Segment] = []
    private var nextSequence = 0
    private let maxSegments = 6

    init(segmentDuration: Double = 1.0) {
        self.segmentDuration = segmentDuration
    }

    // MARK: - Input (M2)

    func appendVideo(_ frame: VideoEncoder.EncodedFrame) {
        // TODO(M2): PES packetize, cut segment on keyframe boundaries.
        _ = frame
    }

    func appendAudio(_ frame: AudioEncoder.EncodedFrame) {
        // TODO(M2): PES packetize interleaved with video by PTS.
        _ = frame
    }

    func reset() {
        lock.lock()
        segments.removeAll()
        nextSequence = 0
        lock.unlock()
    }

    // MARK: - Output (served by StreamServer)

    /// Current live playlist. Valid even before the first segment exists.
    func playlist() -> String {
        lock.lock()
        defer { lock.unlock() }

        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:6",
            "#EXT-X-TARGETDURATION:\(Int(ceil(segmentDuration)))",
            "#EXT-X-MEDIA-SEQUENCE:\(segments.first?.sequence ?? nextSequence)",
            "#EXT-X-INDEPENDENT-SEGMENTS",
        ]
        for segment in segments {
            lines.append(String(format: "#EXTINF:%.3f,", segment.duration))
            lines.append(String(format: "seg_%05d.ts", segment.sequence))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Segment bytes by sequence number, or nil if it has rotated out
    /// of the ring buffer (or doesn't exist yet).
    func segment(sequence: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return segments.first(where: { $0.sequence == sequence })?.data
    }

    var segmentCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return segments.count
    }
}
