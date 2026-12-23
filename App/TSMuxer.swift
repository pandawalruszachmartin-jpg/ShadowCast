import CoreMedia
import Foundation

/// MPEG-TS muxer + HLS segmenter (M2).
///
/// Hand-written on purpose: HLS-TS is the most compatible flavor for Cast
/// receivers (proven in M0), and a minimal TS writer (PAT/PMT/PES, PCR,
/// 90 kHz timestamps) is small and dependency-free. No FFmpeg in the app.
///
/// How it works:
///   - VideoEncoder emits Annex B H.264 access units, AudioEncoder emits
///     raw AAC-LC frames; both carry host-clock CMTime timestamps from
///     ScreenCaptureKit, so they share one timeline.
///   - The first video frame sets the clock origin. Timestamps become
///     90 kHz TS time with a 1.4 s start offset (like ffmpeg) so nothing
///     is ever negative and the receiver has decoder headroom.
///   - Frames collect into the current segment; a keyframe at/after
///     segmentStart + ~1 s closes the segment and opens the next.
///     At close, frames are sorted by PTS and packetized (PAT, PMT, then
///     PES packets), so small audio/video arrival skew doesn't matter.
///   - Last ~10 segments live in a ring buffer; playlist() renders the
///     live HLS playlist. Rotation/format changes close the segment and
///     flag the next one with EXT-X-DISCONTINUITY.
///
/// Thread safety: appends arrive on encoder/capture queues, reads on the
/// HTTP server queue. Everything mutable is behind one lock; segments are
/// immutable Data once cut. The static packet builders are pure functions
/// (mirrored by an off-device Python test validated with ffprobe).
final class TSMuxer {

    struct Segment {
        let sequence: Int
        let data: Data
        let duration: Double
        let discontinuity: Bool
        /// fix11: wall-clock time of this segment's first frame, for
        /// EXT-X-PROGRAM-DATE-TIME. Lets the receiver (Shaka in the
        /// Default Media Receiver) compute the live edge from wall
        /// time instead of guessing from segment counts.
        let startDate: Date?
    }

    /// Segment length target: 1 s. fix11 tried 0.5 s segments +
    /// 2 s cushion + EXT-X-START -1.5: delay dropped to a clean
    /// 3 s (playPosition removal worked) but playback went bursty
    /// — picture updating every ~3 s with the red buffer bar.
    /// Audit (fix12): PDT math verified correct (sign, UTC format,
    /// increments = EXTINF; if anything PDT is ~0.1 s late, the
    /// safe direction) and drift seek cannot fire oftener than
    /// its cap, so neither explains a 3 s cadence. The shallow
    /// buffer does: playhead 1.5 s behind live with segments
    /// publishing in realtime leaves the Default receiver below
    /// its rebuffering goal, so it buffer-play-buffer cycles;
    /// TARGETDURATION=1 with 0.5 s EXTINF also quantizes its
    /// playlist polling, compounding the drain. fix12 keeps the
    /// live-edge start but restores 1 s segments with a deeper
    /// cushion/START (smooth 3-4 s target).
    let segmentDuration: Double

    // TS PIDs. PCR rides on the video PID.
    static let patPID: UInt16 = 0x0000
    static let pmtPID: UInt16 = 0x1000
    static let videoPID: UInt16 = 0x0100
    static let audioPID: UInt16 = 0x0101

    /// Seconds added to every timestamp so the stream doesn't start at 0.
    private static let startOffsetSeconds = 1.4

    private struct Frame {
        let isVideo: Bool
        let pts90: Int64
        let isKeyframe: Bool
        /// PES payload: Annex B H.264 for video, ADTS-framed AAC for audio.
        let payload: Data
    }

    private let lock = NSLock()
    private var segments: [Segment] = []
    private var nextSequence = 0
    private var totalProduced = 0
    /// fix12: 10 segments x 1 s = 10 s window. Playhead sits
    /// ~3 s behind live (EXT-X-START -3); window leaves ~7 s
    /// stall margin before eviction without inviting the
    /// receiver to park at the window start (playPosition is no
    /// longer set, so it shouldn't).
    // fix17: 6 s window. fix16's 20 s window backfired (Dec 23):
    // the receiver parks near the window start, so a bigger
    // window just lets it park deeper (15 s+ true delay at
    // startup, seeks not recovering). A 6 s window caps parking
    // depth; emergency Cast reload (CastManager) handles stalls
    // that push past it instead of eviction margin.
    private let maxSegments = 6
    private var lastSegmentClosedAt: Date?

    /// Host-clock seconds of the first video frame; nil until streaming.
    private var originSeconds: Double?
    /// fix11: wall-clock date when the origin frame reached the
    /// muxer. Anchors PTS -> wall time for PROGRAM-DATE-TIME and
    /// publish-lag. Includes first-frame encode delay (~0.1 s),
    /// close enough for live-edge purposes.
    private var originWallDate: Date?
    /// fix11: seconds between a segment's PTS end (wall-mapped)
    /// and when it actually closed/published. ~0 = production is
    /// realtime; growing = encoder/muxer below realtime.
    // fix13: -999 = no segment closed yet. A real lag can be
    // slightly negative, so -1 collided with valid readings and
    // the UI showed a dash forever.
    private var lastPublishLagSeconds: Double = -999
    private var currentFrames: [Frame] = []
    private var currentSegmentStart90: Int64?
    private var currentSegmentDiscontinuity = false
    private var pendingDiscontinuity = false
    /// Audio that arrived before a segment was open (pre-origin or during
    /// a format-change gap). Merged into the next segment if not stale.
    private var pendingAudio: [Frame] = []
    private var pendingAudioRaw: [(ptsSeconds: Double, data: Data)] = []
    private var lastVideoPTS90: Int64 = 0
    private var continuity: [UInt16: UInt8] = [:]
    /// fix5 diagnostics: how many segments carried EXT-X-DISCONTINUITY,
    /// and the most recent segment's declared duration (EXTINF).
    private var discontinuitySegmentCount = 0
    private var lastSegmentDuration: Double = 0

    init(segmentDuration: Double = 1.0) {
        self.segmentDuration = segmentDuration
    }

    // MARK: - Input

    func appendVideo(_ frame: VideoEncoder.EncodedFrame) {
        let ptsSeconds = CMTimeGetSeconds(frame.presentationTime)
        guard ptsSeconds.isFinite else { return }
        lock.lock()
        defer { lock.unlock() }

        if originSeconds == nil {
            originSeconds = ptsSeconds
            originWallDate = Date()
            // Convert any audio that beat the first video frame.
            for raw in pendingAudioRaw {
                if let pts90 = convert(raw.ptsSeconds), pts90 >= 0 {
                    pendingAudio.append(Frame(isVideo: false, pts90: pts90,
                                               isKeyframe: false,
                                               payload: Self.adtsFrame(raw.data)))
                }
            }
            pendingAudioRaw.removeAll()
        }
        guard let pts90 = convert(ptsSeconds), pts90 >= 0 else { return }
        lastVideoPTS90 = pts90
        let videoFrame = Frame(isVideo: true, pts90: pts90,
                               isKeyframe: frame.isKeyframe, payload: frame.data)

        if let start = currentSegmentStart90 {
            let elapsed = Double(pts90 - start) / 90_000.0
            if frame.isKeyframe && elapsed >= segmentDuration * 0.95 {
                closeSegmentLocked(duration: elapsed, cutoff90: pts90)
                openSegmentLocked(start90: pts90)
                currentFrames.append(videoFrame)
                return
            }
            currentFrames.append(videoFrame)
        } else if frame.isKeyframe {
            openSegmentLocked(start90: pts90)
            currentFrames.append(videoFrame)
        }
        // Non-keyframes with no open segment are dropped: a segment must
        // start with a keyframe or the receiver can't decode it.
    }

    func appendAudio(_ frame: AudioEncoder.EncodedFrame) {
        let ptsSeconds = CMTimeGetSeconds(frame.presentationTime)
        guard ptsSeconds.isFinite else { return }
        lock.lock()
        defer { lock.unlock() }

        guard originSeconds != nil else {
            // Hold briefly; converted when the first video frame lands.
            if pendingAudioRaw.count < 200 {
                pendingAudioRaw.append((ptsSeconds, frame.data))
            }
            return
        }
        guard let pts90 = convert(ptsSeconds), pts90 >= 0 else { return }
        let audioFrame = Frame(isVideo: false, pts90: pts90, isKeyframe: false,
                               payload: Self.adtsFrame(frame.data))
        if let start = currentSegmentStart90 {
            // Drop audio that belongs to an already-closed segment
            // (lagging >0.5 s behind this segment's start): including
            // it would make PTS go backwards across the boundary.
            if pts90 >= start - 45_000 {
                currentFrames.append(audioFrame)
            }
        } else if pendingAudio.count < 200 {
            pendingAudio.append(audioFrame)
        }
    }

    /// Format change (rotation / encoder restart): close the current
    /// segment now and flag the next one as a discontinuity. Timestamps
    /// keep running on the same clock; the tag tells the receiver the
    /// format changed so it reinitializes its decoder.
    func markDiscontinuity() {
        lock.lock()
        defer { lock.unlock() }
        // fix5: coalesce. Repeated discontinuity requests (fix4's
        // re-anchor could fire again on the next real frame) each
        // closed a segment and tagged the next — receivers rebuffer
        // on every EXT-X-DISCONTINUITY, which looks like the picture
        // updating in multi-second jumps. If one is already pending
        // or the open segment is already tagged, this is a no-op.
        if pendingDiscontinuity || currentSegmentDiscontinuity {
            return
        }
        if let start = currentSegmentStart90, currentFrames.contains(where: { $0.isVideo }) {
            let duration = Double(lastVideoPTS90 - start) / 90_000.0 + 1.0 / 30.0
            if duration >= 0.3 {
                closeSegmentLocked(duration: duration)
            }
            // Tiny segment: don't close it just to tag the next one;
            // the pending flag below tags the following segment.
        } else {
            currentFrames.removeAll()
            currentSegmentStart90 = nil
        }
        pendingDiscontinuity = true
    }

    func reset() {
        lock.lock()
        segments.removeAll()
        nextSequence = 0
        totalProduced = 0
        originSeconds = nil
        originWallDate = nil
        lastPublishLagSeconds = -999
        currentFrames.removeAll()
        currentSegmentStart90 = nil
        currentSegmentDiscontinuity = false
        pendingDiscontinuity = false
        pendingAudio.removeAll()
        pendingAudioRaw.removeAll()
        lastVideoPTS90 = 0
        lastSegmentClosedAt = nil
        continuity.removeAll()
        discontinuitySegmentCount = 0
        lastSegmentDuration = 0
        lock.unlock()
    }

    // MARK: - Segment assembly (lock held)

    private func convert(_ ptsSeconds: Double) -> Int64? {
        guard let origin = originSeconds else { return nil }
        let value = (ptsSeconds - origin + Self.startOffsetSeconds) * 90_000.0
        guard value.isFinite, value > -9.0e15, value < 9.0e15 else { return nil }
        return Int64(value.rounded())
    }

    private func openSegmentLocked(start90: Int64) {
        currentSegmentStart90 = start90
        currentSegmentDiscontinuity = pendingDiscontinuity
        pendingDiscontinuity = false
        currentFrames = []
        // Merge pending audio that isn't stale relative to this segment
        // (allow up to 0.5 s before the segment's first video frame;
        // players handle slight audio lead fine).
        for frame in pendingAudio where frame.pts90 >= start90 - 45_000 {
            currentFrames.append(frame)
        }
        pendingAudio.removeAll()
    }

    private func closeSegmentLocked(duration: Double, cutoff90: Int64? = nil) {
        // Audio stamped at/after the next segment's start (silence-fill
        // runs up to the video edge, so this happens routinely) belongs
        // to the next segment, not this one — carry it over instead of
        // letting segment PTS ranges overlap.
        var carryover: [Frame] = []
        var ownFrames = currentFrames
        if let cutoff90 {
            ownFrames = currentFrames.filter { frame in
                if !frame.isVideo && frame.pts90 >= cutoff90 {
                    carryover.append(frame)
                    return false
                }
                return true
            }
        }
        let frames = ownFrames.sorted { a, b in
            if a.pts90 != b.pts90 { return a.pts90 < b.pts90 }
            return a.isVideo && !b.isVideo
        }
        var data = Data()
        data.append(Self.patPacket(continuity: nextContinuity(Self.patPID)))
        data.append(Self.pmtPacket(continuity: nextContinuity(Self.pmtPID)))
        for frame in frames {
            if frame.isVideo {
                let pes = Self.pesHeader(streamID: 0xE0, payloadLength: frame.payload.count,
                                         pts90: frame.pts90, dts90: frame.pts90)
                var pesData = pes
                pesData.append(frame.payload)
                let (packets, cc) = Self.packetize(pid: Self.videoPID, pes: pesData,
                                                   continuity: continuity[Self.videoPID] ?? 0,
                                                   pcr90: frame.pts90,
                                                   randomAccess: frame.isKeyframe)
                continuity[Self.videoPID] = cc
                data.append(packets)
            } else {
                let pes = Self.pesHeader(streamID: 0xC0, payloadLength: frame.payload.count,
                                         pts90: frame.pts90, dts90: nil)
                var pesData = pes
                pesData.append(frame.payload)
                let (packets, cc) = Self.packetize(pid: Self.audioPID, pes: pesData,
                                                   continuity: continuity[Self.audioPID] ?? 0,
                                                   pcr90: nil, randomAccess: false)
                continuity[Self.audioPID] = cc
                data.append(packets)
            }
        }
        // fix11: wall-clock mapping. Segment start PTS90 -> seconds
        // from origin (undo the 1.4 s start offset) -> + origin wall.
        var segmentStartDate: Date?
        if let originWallDate, let start90 = currentSegmentStart90 {
            let startOffset = Double(start90) / 90_000.0 - Self.startOffsetSeconds
            segmentStartDate = originWallDate.addingTimeInterval(startOffset)
            // Publish lag: this segment's content ends at
            // start+duration; if that wall time is well in the past,
            // production is behind realtime.
            let endWall = segmentStartDate!.addingTimeInterval(max(0.1, duration))
            lastPublishLagSeconds = Date().timeIntervalSince(endWall)
        }
        segments.append(Segment(sequence: nextSequence, data: data,
                                duration: max(0.1, duration),
                                discontinuity: currentSegmentDiscontinuity,
                                startDate: segmentStartDate))
        if currentSegmentDiscontinuity {
            discontinuitySegmentCount += 1
        }
        lastSegmentDuration = max(0.1, duration)
        nextSequence += 1
        totalProduced += 1
        if segments.count > maxSegments {
            segments.removeFirst(segments.count - maxSegments)
        }
        lastSegmentClosedAt = Date()
        // Carryover audio waits in pendingAudio; openSegmentLocked
        // merges it into the next segment.
        pendingAudio.append(contentsOf: carryover)
        currentFrames = []
        currentSegmentStart90 = nil
        currentSegmentDiscontinuity = false
    }

    private func nextContinuity(_ pid: UInt16) -> UInt8 {
        let cc = continuity[pid] ?? 0
        continuity[pid] = (cc &+ 1) & 0x0F
        return cc
    }

    // MARK: - Output (served by StreamServer)

    /// Current live playlist. Valid even before the first segment exists.
    func playlist() -> String {
        lock.lock()
        defer { lock.unlock() }

        let maxDuration = segments.map { $0.duration }.max() ?? segmentDuration
        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:6",
            // RFC 8216: EXTINF rounded to nearest int must be
            // <= TARGETDURATION. ceil() let one 1.03 s segment
            // poison this to 2 and slow receiver playlist polling.
            "#EXT-X-TARGETDURATION:\(max(1, Int(maxDuration.rounded())))",
            "#EXT-X-MEDIA-SEQUENCE:\(segments.first?.sequence ?? nextSequence)",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            // fix12: start ~3 s behind live edge. 1 s segments +
            // 5-segment (5 s) load cushion: playhead begins with
            // ~2 s of published segments ahead of it and 3 s of
            // buffer depth, meeting the receiver's rebuffering
            // goal so playback is smooth at ~3-4 s total delay.
            // fix11's -1.5/2 s cushion was below that goal and
            // cycled buffer-play-buffer every ~3 s.
            "#EXT-X-START:TIME-OFFSET=-3.0,PRECISE=NO",
        ]
        for segment in segments {
            if segment.discontinuity {
                lines.append("#EXT-X-DISCONTINUITY")
            }
            if let startDate = segment.startDate {
                lines.append("#EXT-X-PROGRAM-DATE-TIME:\(Self.pdtFormatter.string(from: startDate))")
            }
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

    var totalSegmentsProduced: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalProduced
    }

    /// Seconds since the last segment closed; -1 if none yet.
    /// Healthy streaming keeps this under ~1.5 s.
    var lastSegmentAgeSeconds: Double {
        lock.lock()
        defer { lock.unlock() }
        guard let lastSegmentClosedAt else { return -1 }
        return Date().timeIntervalSince(lastSegmentClosedAt)
    }

    /// Sequence number of the oldest segment in the playlist.
    var mediaSequence: Int {
        lock.lock()
        defer { lock.unlock() }
        return segments.first?.sequence ?? nextSequence
    }

    /// fix5 diagnostics.
    var discontinuityCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return discontinuitySegmentCount
    }

    var lastEXTINF: Double {
        lock.lock()
        defer { lock.unlock() }
        return lastSegmentDuration
    }

    /// fix14: wall-clock anchor of the stream timeline, for
    /// computing true receiver delay in CastManager. Receiver
    /// position is in stream-timeline seconds (PTS/90000, which
    /// includes the 1.4 s start offset), so content wall time =
    /// originWall + (position - 1.4).
    var originWallDateSnapshot: Date? {
        lock.lock()
        defer { lock.unlock() }
        return originWallDate
    }

    /// fix11: segment publish lag in seconds; -999 if none yet
    /// (fix13 — a real lag can be slightly negative).
    /// Healthy ~0-0.3. >1 = production behind realtime.
    var publishLagSeconds: Double {
        lock.lock()
        defer { lock.unlock() }
        return lastPublishLagSeconds
    }

    /// ISO-8601 UTC with milliseconds, as HLS PDT requires.
    private static let pdtFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return formatter
    }()

    // MARK: - Pure TS packet builders (mirrored by off-device tests)

    /// MPEG CRC-32 (poly 0x04C11DB7, init 0xFFFFFFFF, no final XOR).
    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 {
                crc = (crc & 0x8000_0000) != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1
            }
        }
        return crc
    }

    static func patPacket(continuity: UInt8) -> Data {
        var section: [UInt8] = [
            0x00,                   // table_id
            0xB0, 0x0D,             // section_syntax_indicator + section_length 13
            0x00, 0x01,             // transport_stream_id
            0xC1,                   // reserved + version 0 + current_next
            0x00, 0x00,             // section_number, last_section_number
            0x00, 0x01,             // program_number 1
            0xE0 | UInt8(pmtPID >> 8), UInt8(pmtPID & 0xFF),
        ]
        let crc = crc32(section)
        section += [UInt8(crc >> 24), UInt8((crc >> 16) & 0xFF),
                    UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)]
        let payload: [UInt8] = [0x00] + section   // pointer_field + section
        return packetize(pid: patPID, pes: Data(payload), continuity: continuity,
                         pcr90: nil, randomAccess: false).data
    }

    static func pmtPacket(continuity: UInt8) -> Data {
        var section: [UInt8] = [
            0x02,                   // table_id
            0xB0, 0x17,             // section_length 23
            0x00, 0x01,             // program_number
            0xC1, 0x00, 0x00,       // version/current, section numbers
            0xE0 | UInt8(videoPID >> 8), UInt8(videoPID & 0xFF),  // PCR PID
            0xF0, 0x00,             // program_info_length 0
            0x1B,                   // H.264 video
            0xE0 | UInt8(videoPID >> 8), UInt8(videoPID & 0xFF),
            0xF0, 0x00,             // ES_info_length 0
            0x0F,                   // AAC ADTS audio
            0xE0 | UInt8(audioPID >> 8), UInt8(audioPID & 0xFF),
            0xF0, 0x00,
        ]
        let crc = crc32(section)
        section += [UInt8(crc >> 24), UInt8((crc >> 16) & 0xFF),
                    UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)]
        let payload: [UInt8] = [0x00] + section
        return packetize(pid: pmtPID, pes: Data(payload), continuity: continuity,
                         pcr90: nil, randomAccess: false).data
    }

    /// 33-bit PTS/DTS with marker bits. prefix: 0x2 = PTS only,
    /// 0x3 = PTS (with DTS following), 0x1 = DTS.
    static func encodeTimestamp(prefix: UInt8, value90: Int64) -> [UInt8] {
        let v = UInt64(bitPattern: value90) & 0x1_FFFF_FFFF
        return [
            (prefix << 4) | UInt8((v >> 29) & 0x0E) | 0x01,
            UInt8((v >> 22) & 0xFF),
            UInt8((v >> 14) & 0xFE) | 0x01,
            UInt8((v >> 7) & 0xFF),
            UInt8((v << 1) & 0xFE) | 0x01,
        ]
    }

    /// PES header (without payload). Video uses PES_packet_length 0
    /// (allowed for video, avoids overflow on big keyframes); audio
    /// carries its real length.
    static func pesHeader(streamID: UInt8, payloadLength: Int,
                          pts90: Int64, dts90: Int64?) -> Data {
        let headerDataLength = dts90 != nil ? 10 : 5
        var pesLength = 0
        if streamID == 0xC0 {
            pesLength = 3 + headerDataLength + payloadLength
            if pesLength > 0xFFFF { pesLength = 0 }
        }
        var bytes: [UInt8] = [
            0x00, 0x00, 0x01, streamID,
            UInt8((pesLength >> 8) & 0xFF), UInt8(pesLength & 0xFF),
            0x80,                                   // '10' marker, no scrambling
            dts90 != nil ? 0xC0 : 0x80,             // PTS_DTS flags
            UInt8(headerDataLength),
        ]
        bytes += encodeTimestamp(prefix: dts90 != nil ? 0x3 : 0x2, value90: pts90)
        if let dts90 {
            bytes += encodeTimestamp(prefix: 0x1, value90: dts90)
        }
        return Data(bytes)
    }

    /// ADTS header + raw AAC frame. AAC-LC, 48 kHz (sampling index 3),
    /// stereo — matches AudioEncoder's fixed output format.
    static func adtsFrame(_ aac: Data) -> Data {
        let frameLength = aac.count + 7
        let header: [UInt8] = [
            0xFF, 0xF1,                             // sync, MPEG-4, no CRC
            0x4C,                                   // profile LC, 48 kHz, chan hi
            0x80 | UInt8((frameLength >> 11) & 0x03),
            UInt8((frameLength >> 3) & 0xFF),
            UInt8(((frameLength & 0x07) << 5) | 0x1F),
            0xFC,                                   // fullness VBR, 1 raw block
        ]
        var data = Data(header)
        data.append(aac)
        return data
    }

    /// Split PES bytes into 188-byte TS packets. First packet carries
    /// PUSI, optional PCR + random-access indicator; the last packet is
    /// stuffed via its adaptation field. Returns packets + next CC.
    static func packetize(pid: UInt16, pes: Data, continuity: UInt8,
                          pcr90: Int64?, randomAccess: Bool) -> (data: Data, nextContinuity: UInt8) {
        var out = Data()
        var cc = continuity & 0x0F
        var offset = 0
        var first = true
        let bytes = [UInt8](pes)

        while first || offset < bytes.count {
            let remaining = bytes.count - offset
            let needsAdaptation = first && (pcr90 != nil || randomAccess)
            var packet: [UInt8] = [0x47,
                                   UInt8(pid >> 8) | (first ? 0x40 : 0x00),
                                   UInt8(pid & 0xFF),
                                   0]   // adaptation_field_control + CC, filled below

            if remaining >= 184 && !needsAdaptation {
                packet[3] = (1 << 4) | cc
                packet += bytes[offset..<(offset + 184)]
                offset += 184
            } else {
                // Adaptation field stuffs the rest of the packet.
                // With PCR+flags the adaptation field needs >= 7 bytes
                // after its length byte, capping payload at 176; without
                // it, payload can fill all 183 bytes (afLength 0).
                let maxPayload = needsAdaptation ? 176 : 183
                let payloadCount = max(0, min(remaining, maxPayload))
                // adaptation_field_length counts bytes after the length byte:
                // total packet = 4 header + 1 + afLength + payload = 188
                let afLength = 183 - payloadCount
                packet[3] = (3 << 4) | cc
                packet.append(UInt8(afLength))
                if afLength > 0 {
                    // PCR + random-access indicator ride only on the
                    // first packet of the PES.
                    var flags: UInt8 = 0
                    if first && randomAccess { flags |= 0x40 }
                    if first && pcr90 != nil { flags |= 0x10 }
                    packet.append(flags)
                    var stuffing = afLength - 1
                    if first, let pcr90 {
                        let base = UInt64(bitPattern: pcr90) & 0x1_FFFF_FFFF
                        packet += [
                            UInt8((base >> 25) & 0xFF),
                            UInt8((base >> 17) & 0xFF),
                            UInt8((base >> 9) & 0xFF),
                            UInt8((base >> 1) & 0xFF),
                            UInt8(((base & 0x01) << 7) | 0x7E),
                            0x00,   // PCR extension 0
                        ]
                        stuffing -= 6
                    }
                    if stuffing > 0 {
                        packet += [UInt8](repeating: 0xFF, count: stuffing)
                    }
                }
                if payloadCount > 0 {
                    packet += bytes[offset..<(offset + payloadCount)]
                    offset += payloadCount
                }
            }
            out.append(Data(packet))
            cc = (cc &+ 1) & 0x0F
            first = false
        }
        return (out, cc)
    }
}
