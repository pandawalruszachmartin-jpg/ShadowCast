import CoreMedia
import Foundation
import VideoToolbox

/// H.264 encoder (M2; fix6: forced software + self-healing).
///
/// fix6: iOS invalidates *hardware* VTCompressionSessions when the app
/// backgrounds (kVTInvalidSessionErr -12903; documented WebRTC/ffmpeg
/// behavior). Capture kept delivering 60 fps in other apps but encoded
/// frames stopped dead and never resumed — the session was invalid
/// and the framesInFlight guard dropped everything forever. So:
/// - Sessions are created with hardware acceleration disabled
///   (software encoder survives backgrounding), falling back to the
///   default spec only if software creation fails.
/// - Any encode/callback error, or a >2 s callback stall with frames
///   in flight, tears the session down; the next frame recreates it
///   with a forced keyframe. Healing is throttled to ~1/sec.
///
/// - VTCompressionSession, H.264 Main profile + CAVLC (fix10 speed),
///   real-time mode, no
///   B-frames (AllowFrameReordering = false) so PTS == DTS and latency
///   stays low.
/// - fix10: output size = fixed landscape canvas per preset
///   (960×540 / 1280×720 / 1920×1080) in BOTH orientations.
///   VideoToolbox pixel-transfer letterbox scaling fits the upright
///   source frame inside the canvas with black bars (portrait
///   pillarboxed, landscape letterboxed). Stream resolution never
///   changes on rotation, so the Cast receiver's load-time aspect
///   lock (which fix9's reload could not break) is a non-issue.
/// - Keyframe forced at least every 1 s (by PTS) so the TS muxer
///   can cut 1 s HLS segments on keyframes; MaxKeyFrameInterval
///   backs it up. (fix11 tried 0.5 s keyframes/segments: delay hit
///   3 s but playback went bursty — see TSMuxer fix12 note.)
/// - Input throttled to the preset frame rate (30 fps): excess frames
///   are dropped, never queued. If the encoder falls behind (too many
///   frames in flight), frames drop instead of piling up latency.
/// - Rotation: content change only — same session, no discontinuity,
///   no Cast reload. Session recreates only on preset (canvas)
///   change or self-healing; onFormatChange fires for preset change.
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
    // fix6 diagnostics / self-healing state
    /// "software", "hardware-fallback", or "none" before first session.
    private var encoderMode = "none"
    private var sessionResetCount = 0
    private var lastEncodeError: OSStatus = noErr
    private var lastCallbackTime = Date()
    private var lastHealTime = Date.distantPast
    /// After a heal, session recreation waits until this time
    /// (throttles recreation to ~1/sec if errors persist).
    private var recreateNotBefore = Date.distantPast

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
        encoderMode = "none"
        sessionResetCount = 0
        lastEncodeError = noErr
        lastCallbackTime = Date()
        lastHealTime = .distantPast
        recreateNotBefore = .distantPast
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

    var stats: (encoded: Int, dropped: Int, width: Int, height: Int,
                mode: String, resets: Int, lastError: Int32) {
        lock.lock()
        defer { lock.unlock() }
        return (encodedCount, droppedCount, sessionWidth, sessionHeight,
                encoderMode, sessionResetCount, lastEncodeError)
    }

    /// fix6: tear down a broken/stalled session so the next frame
    /// recreates it (forced keyframe via lastKeyframePTS = nil).
    /// Lock must be held. Recreation is throttled to ~1/sec: if heals
    /// come faster than that, encode() drops frames until the
    /// cooldown expires instead of spinning session creation.
    private func healSessionLocked(reason: String) {
        let now = Date()
        teardownSessionLocked()
        lastEncodedPTS = nil
        lastKeyframePTS = nil
        sessionResetCount += 1
        if now.timeIntervalSince(lastHealTime) < 1.0 {
            recreateNotBefore = now.addingTimeInterval(1.0)
        }
        lastHealTime = now
        lastCallbackTime = now
        NSLog("ShadowCast: encoder session reset (%@), total %d",
              reason, sessionResetCount)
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

        // fix6 watchdog: frames in flight but no callback for >2 s =
        // stalled/invalidated session (the backgrounding failure mode
        // where EncodeFrame "succeeds" but output never arrives).
        // Reset and fall through so this frame encodes on a fresh
        // session instead of being dropped by the backlog guard.
        if framesInFlight > 4,
           Date().timeIntervalSince(lastCallbackTime) > 2.0 {
            healSessionLocked(reason: "callback stall")
        }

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
        // fix10: 4 in flight (~130 ms at 30 fps) instead of 6 —
        // software encode on High can fall behind, and a deep VT
        // queue is pure added latency; dropping beats lagging.
        if framesInFlight > 4 {
            droppedCount += 1
            lock.unlock()
            return
        }

        // fix10: fixed canvas regardless of source aspect. Rotation
        // changes only the letterbox fit inside the canvas, never
        // the session size.
        let fitted = (width: currentPreset.canvasWidth,
                      height: currentPreset.canvasHeight)
        var formatChanged = false
        if session == nil, Date() < recreateNotBefore {
            // fix6 heal cooldown: drop rather than recreate >1/sec.
            droppedCount += 1
            lock.unlock()
            return
        }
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
            droppedCount += 1
            lastEncodeError = status
            // fix6: -12903 (kVTInvalidSessionErr) after backgrounding,
            // or any encode error — session is unusable; heal so the
            // next frame recreates it. Only if this frame's session is
            // still the current one.
            if gen == generation, running {
                healSessionLocked(reason: "encode error \(status)")
            } else {
                framesInFlight = max(0, framesInFlight - 1)
            }
            lock.unlock()
        }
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
        // fix6: force the software encoder. Hardware sessions are
        // invalidated by iOS on backgrounding (-12903); software
        // encoding keeps working while the app is backgrounded.
        // EnableHardwareAccelerated=false forbids the hardware
        // encoder. (RequireHardwareAccelerated is deliberately NOT
        // set: per the VT headers, setting it implies Enable and
        // makes the Enable key a no-op.)
        let softwareSpec: CFDictionary = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String:
                NSNumber(value: false),
        ] as CFDictionary

        func create(spec: CFDictionary?) -> (OSStatus, VTCompressionSession?) {
            var newSession: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil,
                width: Int32(width),
                height: Int32(height),
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: spec,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: videoEncoderOutputCallback,
                refcon: Unmanaged.passUnretained(self).toOpaque(),
                compressionSessionOut: &newSession)
            return (status, newSession)
        }

        var (status, createdSession) = create(spec: softwareSpec)
        if status == noErr, createdSession != nil {
            encoderMode = "software"
        } else {
            // Software creation failed (unexpected) — fall back to the
            // default spec so mirroring still works in foreground;
            // self-healing covers background invalidation.
            NSLog("ShadowCast: software VTCompressionSessionCreate failed: %d, falling back", status)
            (status, createdSession) = create(spec: nil)
            if status == noErr, createdSession != nil {
                encoderMode = "hardware-fallback"
            }
        }
        guard status == noErr, let created = createdSession else {
            NSLog("ShadowCast: VTCompressionSessionCreate failed: %d", status)
            lastEncodeError = status
            return nil
        }
        // Verify what VT actually selected; if hardware snuck in
        // despite the spec, say so in stats (backgrounding will
        // invalidate it and self-healing becomes the only defense).
        var usingHardware: CFTypeRef?
        if VTSessionCopyProperty(
            created,
            key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
            allocator: nil,
            valueOut: &usingHardware) == noErr,
           let flag = usingHardware as? NSNumber, flag.boolValue {
            encoderMode = "hardware"
        }

        func setProperty(_ key: CFString, _ value: CFTypeRef) {
            let result = VTSessionSetProperty(created, key: key, value: value)
            if result != noErr {
                NSLog("ShadowCast: VTSessionSetProperty %@ failed: %d", key as String, result)
            }
        }
        setProperty(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        // fix10 latency: Main profile + CAVLC entropy +
        // prioritize-speed. Software H.264 at canvas size may run
        // below realtime (Balanced delay grew to 9 s); CABAC/High
        // are the expensive paths. Constants verified 2026-12-21
        // (Apple VT docs / ffmpeg videotoolboxenc):
        // kVTProfileLevel_H264_Main_AutoLevel,
        // kVTCompressionPropertyKey_H264EntropyMode +
        // kVTH264EntropyMode_CAVLC (Main+CAVLC is a compatible
        // pairing; CAVLC with High is undefined per VT docs),
        // kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality.
        // Chromecast decodes Main profile fine.
        // M6.4: Baseline profile for Game preset — cheapest encode
        // path, quality be damned, latency is the product.
        setProperty(kVTCompressionPropertyKey_ProfileLevel,
                    preset == .game ? kVTProfileLevel_H264_Baseline_AutoLevel
                                    : kVTProfileLevel_H264_Main_AutoLevel)
        setProperty(kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CAVLC)
        setProperty(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        setProperty(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: preset.videoBitrate))
        setProperty(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: preset.framesPerSecond))
        setProperty(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: max(1, preset.framesPerSecond)))
        setProperty(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 1.0))
        setProperty(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        // fix10: letterbox-fit source frames into the fixed canvas
        // (black bars, aspect preserved) instead of stretching.
        // Constants verified against Apple VideoToolbox docs
        // 2026-12-21: kVTCompressionPropertyKey_PixelTransferProperties
        // configures the VTPixelTransferSession VT uses to move
        // source frames into encoder buffers;
        // kVTPixelTransferPropertyKey_ScalingMode accepts
        // kVTScalingMode_Letterbox. VT already scales every frame
        // into the session size on this path (background-safe since
        // fix6); this only changes the scaling mode. If a future
        // encoder ignores it, the symptom is a stretched picture —
        // then CPU compositing is the fallback.
        let pixelTransfer: CFDictionary = [
            kVTPixelTransferPropertyKey_ScalingMode as String:
                kVTScalingMode_Letterbox as String,
            kVTPixelTransferPropertyKey_RealTime as String: true,
        ] as CFDictionary
        setProperty(kVTCompressionPropertyKey_PixelTransferProperties,
                    pixelTransfer)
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
        lastCallbackTime = Date()
        let stale = gen != generation || !running
        if !stale, status != noErr {
            // fix6: callback-reported encode failure (e.g. -12903
            // invalid session after backgrounding) — heal.
            lastEncodeError = status
            healSessionLocked(reason: "callback error \(status)")
        }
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
