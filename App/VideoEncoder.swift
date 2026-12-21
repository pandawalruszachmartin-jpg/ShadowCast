import CoreMedia
import Foundation
import VideoToolbox

/// H.264 hardware encoder (M2).
///
/// - VTCompressionSession, H.264 High profile, real-time mode, no
///   B-frames (AllowFrameReordering = false) so PTS == DTS and latency
///   stays low.
/// - Output size = source frame fit into the preset bounding box with
///   aspect preserved and even dimensions. VideoToolbox scales the
///   input pixel buffer to the session size.
/// - Keyframe forced at least every 1 s (by PTS) so the TS muxer can
///   cut 1 s HLS segments on keyframes; MaxKeyFrameInterval backs it up.
/// - Input throttled to the preset frame rate (30 fps): excess frames
///   are dropped, never queued. If the encoder falls behind (too many
///   frames in flight), frames drop instead of piling up latency.
/// - Rotation / size change: the session is recreated at the new fitted
///   size, the next frame is a forced keyframe, and onFormatChange
///   fires so the muxer can flag a playlist discontinuity.
/// - Output is Annex B: AUD + (SPS/PPS on keyframes) + NAL units with
///   start codes, converted from VideoToolbox's AVCC length-prefixed
///   format.
///
/// Threading: encode() is called on the video sample queue; the
/// VideoToolbox callback fires on its own queue. Shared state is
/// lock-protected; onEncodedFrame is invoked outside the lock.
final class VideoEncoder {

    /// One encoded access unit, ready for the TS muxer.
    struct EncodedFrame {
        /// Annex B H.264 data (AUD + parameter sets on keyframes + slices).
        let data: Data
        let presentationTime: CMTime
        let isKeyframe: Bool
    }

    private let lock = NSLock()
    private var preset: QualityPreset = .balanced
    private var session: VTCompressionSession?
    private var sessionWidth = 0
    private var sessionHeight = 0
    /// Bumped whenever the session is recreated; stale callbacks from a
    /// torn-down session check it and drop their output.
    private var generation = 0
    private var lastEncodedPTS: CMTime?
    private var lastKeyframePTS: CMTime?
    private var framesInFlight = 0
    private var encodedCount = 0
    private var droppedCount = 0
    private var running = false

    /// Called on the encoder callback queue for each encoded frame.
    var onEncodedFrame: ((EncodedFrame) -> Void)?
    /// Called (on the video sample queue) when the encoded size changes
    /// mid-stream, before the first frame at the new size is encoded.
    var onFormatChange: (() -> Void)?

    // MARK: - Lifecycle

    func configure(preset: QualityPreset) {
        lock.lock()
        self.preset = preset
        lock.unlock()
    }

    func start() {
        lock.lock()
        running = true
        lastEncodedPTS = nil
        lastKeyframePTS = nil
        encodedCount = 0
        droppedCount = 0
        lock.unlock()
    }

    func stop() {
        lock.lock()
        running = false
        let old = session
        session = nil
        sessionWidth = 0
        sessionHeight = 0
        generation += 1
        framesInFlight = 0
        lock.unlock()
        if let old {
            VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(old)
        }
    }

    var stats: (encoded: Int, dropped: Int, width: Int, height: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (encodedCount, droppedCount, sessionWidth, sessionHeight)
    }

    // MARK: - Encoding (video sample queue)

    func encode(sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        encode(pixelBuffer: pixelBuffer,
               pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }

    /// Encode one pixel buffer at an explicit PTS. Also used by the
    /// pipeline's frame-repeat timer: ScreenCaptureKit only delivers
    /// frames on screen change, so a static screen would otherwise
    /// starve the muxer (no keyframes -> no segment cuts -> receiver
    /// buffers forever). Re-encoding the last frame at ~10 fps with
    /// advancing PTS keeps segments cutting every ~1 s; identical
    /// content compresses to almost nothing between keyframes.
    func encode(pixelBuffer: CVPixelBuffer, pts: CMTime) {
        let sourceWidth = CVPixelBufferGetWidth(pixelBuffer)
        let sourceHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard sourceWidth > 0, sourceHeight > 0, pts.isValid else { return }

        lock.lock()
        guard running else {
            lock.unlock()
            return
        }
        let currentPreset = preset

        // Throttle to preset fps; drop, never queue.
        if let last = lastEncodedPTS {
            let delta = CMTimeGetSeconds(CMTimeSubtract(pts, last))
            if delta < 1.0 / Double(currentPreset.framesPerSecond) - 0.002 {
                droppedCount += 1
                lock.unlock()
                return
            }
        }
        // Encoder backlog guard: real-time mode should keep up, but if
        // callbacks stall, dropping beats accumulating latency.
        if framesInFlight > 6 {
            droppedCount += 1
            lock.unlock()
            return
        }

        let fitted = Self.fitSize(sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                  maxWidth: currentPreset.maxWidth,
                                  maxHeight: currentPreset.maxHeight)
        var formatChanged = false
        if session == nil || fitted.width != sessionWidth || fitted.height != sessionHeight {
            formatChanged = session != nil
            teardownSessionLocked()
            session = makeSession(width: fitted.width, height: fitted.height,
                                  preset: currentPreset)
            sessionWidth = fitted.width
            sessionHeight = fitted.height
            lastKeyframePTS = nil
            if session == nil {
                droppedCount += 1
                lock.unlock()
                return
            }
        }
        guard let activeSession = session else {
            lock.unlock()
            return
        }

        let forceKeyframe = lastKeyframePTS == nil
            || CMTimeGetSeconds(CMTimeSubtract(pts, lastKeyframePTS!)) >= 1.0
        if forceKeyframe {
            lastKeyframePTS = pts
        }
        lastEncodedPTS = pts
        framesInFlight += 1
        let gen = generation
        lock.unlock()

        if formatChanged {
            onFormatChange?()
        }

        var frameProperties: CFDictionary?
        if forceKeyframe {
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
        }
        let refCon = Unmanaged.passRetained(FrameContext(encoder: self, generation: gen))
        let status = VTCompressionSessionEncodeFrame(
            activeSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: CMTimeScale(currentPreset.framesPerSecond)),
            frameProperties: frameProperties,
            sourceFrameRefcon: refCon.toOpaque(),
            infoFlagsOut: nil)
        if status != noErr {
            refCon.release()
            lock.lock()
            framesInFlight = max(0, framesInFlight - 1)
            droppedCount += 1
            lock.unlock()
        }
    }

    /// Fit source into bounding box, aspect preserved, even dimensions,
    /// never upscale beyond source.
    static func fitSize(sourceWidth: Int, sourceHeight: Int,
                        maxWidth: Int, maxHeight: Int) -> (width: Int, height: Int) {
        let scale = min(Double(maxWidth) / Double(sourceWidth),
                        Double(maxHeight) / Double(sourceHeight), 1.0)
        var width = Int((Double(sourceWidth) * scale).rounded())
        var height = Int((Double(sourceHeight) * scale).rounded())
        width = max(2, width - (width % 2))
        height = max(2, height - (height % 2))
        return (width, height)
    }

    // MARK: - Session management (lock held)

    private func teardownSessionLocked() {
        if let old = session {
            session = nil
            generation += 1
            framesInFlight = 0
            // Invalidate without completing: pending frames are dropped,
            // which is fine at a rotation, and it avoids waiting on the
            // callback queue while holding the lock.
            VTCompressionSessionInvalidate(old)
        }
    }

    private func makeSession(width: Int, height: Int, preset: QualityPreset) -> VTCompressionSession? {
        var newSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: videoEncoderOutputCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &newSession)
        guard status == noErr, let created = newSession else {
            NSLog("ShadowCast: VTCompressionSessionCreate failed: %d", status)
            return nil
        }

        func setProperty(_ key: CFString, _ value: CFTypeRef) {
            let result = VTSessionSetProperty(created, key: key, value: value)
            if result != noErr {
                NSLog("ShadowCast: VTSessionSetProperty %@ failed: %d", key as String, result)
            }
        }
        setProperty(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        setProperty(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        setProperty(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: preset.videoBitrate))
        setProperty(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: preset.framesPerSecond))
        setProperty(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: preset.framesPerSecond))
        setProperty(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 1.0))
        setProperty(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        // Cap bursts at ~1.5x average bitrate over 1 s windows so a
        // keyframe spike doesn't swamp the Wi-Fi link.
        let burstBytes = NSNumber(value: preset.videoBitrate * 3 / 16)
        setProperty(kVTCompressionPropertyKey_DataRateLimits,
                    [burstBytes, NSNumber(value: 1.0)] as CFArray)

        VTCompressionSessionPrepareToEncodeFrames(created)
        return created
    }

    // MARK: - Output callback handling

    fileprivate final class FrameContext {
        let encoder: VideoEncoder
        let generation: Int
        init(encoder: VideoEncoder, generation: Int) {
            self.encoder = encoder
            self.generation = generation
        }
    }

    fileprivate func handleEncoded(status: OSStatus, sampleBuffer: CMSampleBuffer?,
                                   generation gen: Int) {
        lock.lock()
        framesInFlight = max(0, framesInFlight - 1)
        let stale = gen != generation || !running
        lock.unlock()
        guard !stale, status == noErr, let sampleBuffer,
              CMSampleBufferDataIsReady(sampleBuffer) else {
            return
        }
        guard let annexB = Self.annexBData(from: sampleBuffer) else { return }

        lock.lock()
        encodedCount += 1
        lock.unlock()

        onEncodedFrame?(EncodedFrame(
            data: annexB.data,
            presentationTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
            isKeyframe: annexB.isKeyframe))
    }

    /// Convert a VideoToolbox AVCC sample buffer to Annex B, prepending
    /// AUD and (on keyframes) SPS/PPS from the format description.
    static func annexBData(from sampleBuffer: CMSampleBuffer) -> (data: Data, isKeyframe: Bool)? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }
        // Keyframe = no NotSync attachment.
        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFDictionary.self)
            if let value = CFDictionaryGetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()) {
                isKeyframe = !CFBooleanGetValue(unsafeBitCast(value, to: CFBoolean.self))
            }
        }

        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0,
                                                 lengthAtOffsetOut: nil,
                                                 totalLengthOut: &totalLength,
                                                 dataPointerOut: &dataPointer)
        guard status == noErr, let base = dataPointer, totalLength > 0 else { return nil }
        let bytes = UnsafeRawBufferPointer(start: base, count: totalLength)

        // NAL length size (usually 4) + parameter sets from format desc.
        var parameterSets: [Data] = []
        var nalLengthSize: Int32 = 4
        var index = 0
        while true {
            var paramPointer: UnsafePointer<UInt8>?
            var paramSize = 0
            var paramCount = 0
            let result = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDescription, parameterSetIndex: index,
                parameterSetPointerOut: &paramPointer,
                parameterSetSizeOut: &paramSize,
                parameterSetCountOut: &paramCount,
                nalUnitHeaderLengthOut: &nalLengthSize)
            if result != noErr { break }
            if let paramPointer, paramSize > 0 {
                parameterSets.append(Data(bytes: paramPointer, count: paramSize))
            }
            index += 1
            if index >= paramCount { break }
        }
        let lengthSize = max(1, min(4, Int(nalLengthSize)))

        var out = Data()
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        // AUD (access unit delimiter, pic_type 7 = any slice types).
        out.append(contentsOf: startCode)
        out.append(contentsOf: [0x09, 0xF0])
        if isKeyframe {
            for set in parameterSets {
                out.append(contentsOf: startCode)
                out.append(set)
            }
        }
        var offset = 0
        while offset + lengthSize <= totalLength {
            var nalLength = 0
            for i in 0..<lengthSize {
                nalLength = (nalLength << 8) | Int(bytes[offset + i])
            }
            offset += lengthSize
            guard nalLength > 0, offset + nalLength <= totalLength else { break }
            let nalType = bytes[offset] & 0x1F
            // SPS/PPS already prepended from the format description.
            if nalType != 7 && nalType != 8 {
                out.append(contentsOf: startCode)
                out.append(Data(bytes: base + offset, count: nalLength))
            }
            offset += nalLength
        }
        return (out, isKeyframe)
    }
}

/// VideoToolbox C callback. The session refcon is the VideoEncoder
/// (unretained — the encoder owns the session and invalidates it in
/// stop() before it can be deallocated); the frame refcon is a retained
/// FrameContext carrying the generation.
private func videoEncoderOutputCallback(
    outputCallbackRefCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTEncodeInfoFlags,
    sampleBuffer: CMSampleBuffer?
) {
    guard let sourceFrameRefCon else { return }
    let context = Unmanaged<VideoEncoder.FrameContext>
        .fromOpaque(sourceFrameRefCon).takeRetainedValue()
    if infoFlags.contains(.frameDropped) {
        context.encoder.handleEncoded(status: status, sampleBuffer: nil,
                                      generation: context.generation)
        return
    }
    context.encoder.handleEncoded(status: status, sampleBuffer: sampleBuffer,
                                  generation: context.generation)
}
