import CoreMedia
import CoreVideo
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
    let muxer = TSMuxer(segmentDuration: 1.0)  // fix12: back to 1 s (see TSMuxer)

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
    // fix7 orientation state (lock-protected). Raw value is the
    // SCStreamFrameInfo.videoOrientation attachment (-1 = absent);
    // rotation is what we apply to make the frame upright.
    private var lastOrientationRawValue = -1
    private var lastOrientationLabel = "unknown"
    private var lastOrientationSource = "none"
    private var lastGravityX: Double = 0
    private var lastGravityY: Double = 0
    private var lastContentRectLabel = "—"
    private var lastRotation: FrameRotation = .none
    /// fix8: layered orientation signals (attachment not delivered
    /// on iOS 27.2.1). Tracker owned by CaptureManager.
    var orientationTracker: OrientationTracker?
    /// Manual escape hatch: .auto trusts signals; the rest force a
    /// posture. fix10 splits forced landscape by direction, using
    /// the fix9 auto mapping (proven correct on-device):
    /// landscapeLeft = phone turned left / top edge left -> rotate
    /// CCW (this was fix9's single forced "Landscape"; Zach: turning
    /// left looked good), landscapeRight = top edge right -> CW.
    enum OrientationOverride: String, CaseIterable, Identifiable {
        case auto, portrait, landscapeLeft, landscapeRight
        var id: String { rawValue }
        var displayName: String {
            switch self {
            case .auto: return "Auto"
            case .portrait: return "Portrait"
            case .landscapeLeft: return "Land L"
            case .landscapeRight: return "Land R"
            }
        }
    }
    private var orientationOverride: OrientationOverride = .auto

    func setOrientationOverride(_ override: OrientationOverride) {
        lock.lock()
        orientationOverride = override
        lock.unlock()
    }
    /// Pipeline-side 30 fps pre-throttle so rotation (CPU transpose of
    /// a ~3 MP frame) only runs on frames the encoder will accept,
    /// not on all 60 fps capture delivers.
    private var lastForwardedPTSSeconds: Double?
    private var presetFramesPerSecond = 30
    // Rotated-frame buffer pool (video queue only; round-robin so the
    // encoder's async reads never race a rewrite).
    private var rotationPool: [CVPixelBuffer] = []
    private var rotationPoolIndex = 0
    private var rotationPoolKey = ""
    private var repeatTimer: DispatchSourceTimer?
    private let repeatQueue = DispatchQueue(label: "shadowcast.repeat", qos: .userInitiated)

    init() {
        videoEncoder.onEncodedFrame = { [weak self] frame in
            self?.muxer.appendVideo(frame)
            // M6.1 tee: native receiver gets the same Annex B units.
            NativeTransport.shared.sendVideo(
                data: frame.data,
                ptsUs: Int64(CMTimeGetSeconds(frame.presentationTime) * 1_000_000),
                isKeyframe: frame.isKeyframe)
        }
        videoEncoder.onFormatChange = { [weak self] in
            // Rotation: close the segment, flag discontinuity.
            self?.muxer.markDiscontinuity()
        }
        audioEncoder.onEncodedFrame = { [weak self] frame in
            self?.muxer.appendAudio(frame)
            // M6.2 tee: native receiver audio.
            NativeTransport.shared.sendAudio(
                data: frame.data,
                ptsUs: Int64(CMTimeGetSeconds(frame.presentationTime) * 1_000_000))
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
        lastOrientationRawValue = -1
        lastOrientationLabel = "unknown"
        lastOrientationSource = "none"
        lastGravityX = 0
        lastGravityY = 0
        lastContentRectLabel = "—"
        lastRotation = .none
        lastForwardedPTSSeconds = nil
        presetFramesPerSecond = preset.framesPerSecond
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

    /// fix7: `orientationRawValue` is the SCStreamFrameInfo
    /// .videoOrientation attachment (new in iOS 27), extracted by
    /// SampleHandler; -1 when absent. SCK delivers portrait-dimension
    /// buffers whose content is rotated when the phone is sideways
    /// (observed: TV picture rotated inside a portrait frame), so we
    /// rotate to upright on CPU before encoding. No GPU/Metal —
    /// background-safe, like the software encoder (fix6).
    /// Per-frame attachment info extracted by SampleHandler.
    struct FrameInfo {
        var orientationRawValue: Int = -1
        var contentRectWidth: Double = 0
        var contentRectHeight: Double = 0
        var screenRectWidth: Double = 0
        var screenRectHeight: Double = 0
    }

    func handleVideo(_ sampleBuffer: CMSampleBuffer, frameInfo: FrameInfo = FrameInfo()) {
        let orientationRawValue = frameInfo.orientationRawValue
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        guard pts.isFinite,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            videoEncoder.encode(sampleBuffer: sampleBuffer)
            return
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let interpreted = resolveOrientation(frameInfo: frameInfo,
                                             width: width, height: height)

        lock.lock()
        if firstVideoPTSSeconds == nil { firstVideoPTSSeconds = pts }
        // fix5: 3 s was too eager — ordinary stalls tripped it and
        // each discontinuity makes the receiver rebuffer. Only a
        // true suspension-scale gap (>10 s) earns a discontinuity;
        // smaller gaps just play through as a brief freeze.
        let jumped = latestVideoPTSSeconds.map { pts - $0 > 10.0 } ?? false
        latestVideoPTSSeconds = pts
        lastOrientationRawValue = orientationRawValue
        lastOrientationLabel = interpreted.label
        lastOrientationSource = interpreted.source
        lastGravityX = interpreted.gravityX
        lastGravityY = interpreted.gravityY
        lastContentRectLabel = interpreted.contentRectLabel
        lastRotation = interpreted.rotation
        // Anchor frame-repeat on every real frame (even throttled
        // ones) so repeat never fires while capture is flowing.
        lastRealFramePTSSeconds = pts
        lastRealFrameWallTime = Date()
        // Pre-throttle to preset fps: rotation is a full-frame CPU
        // transpose; don't pay it for frames the encoder would drop.
        let throttled = lastForwardedPTSSeconds.map {
            pts - $0 < 1.0 / Double(presetFramesPerSecond) - 0.002
        } ?? false
        if !throttled { lastForwardedPTSSeconds = pts }
        lock.unlock()

        if jumped {
            muxer.markDiscontinuity()
        }
        // fix10: rotationChanged deliberately does NOT mark a
        // discontinuity anymore. Fixed canvas = same resolution,
        // same SPS; a discontinuity only makes the receiver
        // rebuffer (a lag contributor in fix9). Content just
        // changes inside the canvas.
        guard !throttled else { return }

        // Rotate to upright if needed; fall back to the raw buffer
        // if rotation fails (unknown pixel format etc.) — a sideways
        // picture beats no picture.
        var upright = pixelBuffer
        if interpreted.rotation != .none,
           let rotated = rotate(pixelBuffer, rotation: interpreted.rotation) {
            upright = rotated
        }

        lock.lock()
        // Retain the latest *upright* frame for frame-repeat, so a
        // static landscape screen repeats landscape, not sideways.
        lastPixelBuffer = upright
        lock.unlock()

        videoEncoder.encode(pixelBuffer: upright,
                            pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }

    /// Rotation to apply to make a frame upright.
    enum FrameRotation: Equatable {
        case none, clockwise90, counterClockwise90, rotate180
        var label: String {
            switch self {
            case .none: return "none"
            case .clockwise90: return "CW"
            case .counterClockwise90: return "CCW"
            case .rotate180: return "180"
            }
        }
    }

    /// Map the videoOrientation attachment to a rotation.
    ///
    /// ASSUMPTION (undocumented value type): AVCaptureVideoOrientation
    /// raw values — 1 portrait, 2 portraitUpsideDown, 3 landscapeRight,
    /// 4 landscapeLeft. The key is literally named "videoOrientation",
    /// matching AVCapture's term. CGImagePropertyOrientation aliases
    /// 6 (.right) / 8 (.left) are also accepted as landscape, since
    /// ReplayKit's orientation attachment used that convention; both
    /// conventions agree that 1 = upright. The raw value is surfaced
    /// in stats so a wrong-direction result is one flip to fix.
    ///
    /// Direction (fix9, flipped after on-device test): fix8's mapping
    /// produced a horizontal but UPSIDE-DOWN picture, i.e. exactly
    /// 180° off — the content sits the opposite way in the buffer
    /// from what we assumed. landscapeRight now rotates CCW,
    /// landscapeLeft CW.
    ///
    /// Dimension guard: if the buffer already has landscape
    /// dimensions, SCK has done the rotation for us — don't rotate
    /// again. (180° always applies; dimensions can't reveal it.)
    static func interpretOrientation(rawValue: Int, width: Int, height: Int)
        -> (rotation: FrameRotation, label: String) {
        switch rawValue {
        case 1:
            return (.none, "portrait")
        case 2:
            return (.rotate180, "upside-down")
        case 3, 6:
            return width >= height
                ? (.none, "landscape-right (already landscape dims)")
                : (.counterClockwise90, "landscape-right")
        case 4, 8:
            return width >= height
                ? (.none, "landscape-left (already landscape dims)")
                : (.clockwise90, "landscape-left")
        default:
            return (.none, "unknown")
        }
    }

    /// fix8 layered resolution. Priority: manual override >
    /// videoOrientation attachment (absent on iOS 27.2.1, kept in
    /// case) > contentRect/screenRect landscape aspect (direction
    /// from motion/device) > CoreMotion gravity > UIDevice.
    /// A portrait contentRect aspect is NOT a veto: it may simply
    /// mirror the portrait buffer while sideways, which is exactly
    /// the failure we're routing around.
    private func resolveOrientation(frameInfo: FrameInfo, width: Int, height: Int)
        -> (rotation: FrameRotation, label: String, source: String,
            gravityX: Double, gravityY: Double, contentRectLabel: String) {
        let snap = orientationTracker?.snapshot
        let gx = snap?.gravityX ?? 0
        let gy = snap?.gravityY ?? 0
        let contentLabel: String
        if frameInfo.contentRectWidth > 0 {
            contentLabel = "\(Int(frameInfo.contentRectWidth))×\(Int(frameInfo.contentRectHeight))"
        } else if frameInfo.screenRectWidth > 0 {
            contentLabel = "screen \(Int(frameInfo.screenRectWidth))×\(Int(frameInfo.screenRectHeight))"
        } else {
            contentLabel = "—"
        }
        func result(_ rotation: FrameRotation, _ label: String, _ source: String)
            -> (FrameRotation, String, String, Double, Double, String) {
            (rotation, label, source, gx, gy, contentLabel)
        }
        // Dimension guard shared by all landscape paths: buffer
        // already landscape => SCK rotated for us, don't re-rotate.
        let bufferLandscape = width >= height
        func landscape(_ posture: OrientationTracker.Posture, _ source: String)
            -> (FrameRotation, String, String, Double, Double, String) {
            // fix9 flip: fix8 mapping was 180° off on-device
            // (horizontal but upside down). topEdgeLeft now rotates
            // CCW, topEdgeRight CW.
            if posture == .topEdgeRight {
                return result(bufferLandscape ? .none : .clockwise90,
                              "landscape-left", source)
            }
            return result(bufferLandscape ? .none : .counterClockwise90,
                          "landscape-right", source)
        }

        lock.lock()
        let override = orientationOverride
        lock.unlock()
        switch override {
        case .portrait:
            return result(.none, "portrait", "manual")
        case .landscapeLeft:
            return result(bufferLandscape ? .none : .counterClockwise90,
                          "landscape-right", "manual")
        case .landscapeRight:
            return result(bufferLandscape ? .none : .clockwise90,
                          "landscape-left", "manual")
        case .auto:
            break
        }

        if frameInfo.orientationRawValue >= 1 {
            let att = Self.interpretOrientation(rawValue: frameInfo.orientationRawValue,
                                                width: width, height: height)
            if att.label != "unknown" {
                return result(att.rotation, att.label, "attachment")
            }
        }

        let contentLandscape = frameInfo.contentRectWidth > frameInfo.contentRectHeight * 1.1
            && frameInfo.contentRectHeight > 0
        let screenLandscape = frameInfo.screenRectWidth > frameInfo.screenRectHeight * 1.1
            && frameInfo.screenRectHeight > 0
        if (contentLandscape || screenLandscape) && !bufferLandscape {
            let source = contentLandscape ? "contentRect" : "screenRect"
            if let snap, snap.motionPosture.isLandscape {
                return landscape(snap.motionPosture, source + "+motion")
            }
            if let snap, snap.devicePosture.isLandscape {
                return landscape(snap.devicePosture, source + "+device")
            }
            // Aspect says landscape, direction unknown: default to
            // the topEdgeLeft mapping (now CCW, fix9); gravity in
            // stats will show if it's backwards.
            return landscape(.topEdgeLeft, source)
        }

        if let snap, snap.motionPosture != .unknown {
            let stale = snap.motionAgeSeconds > 3
            let source = stale ? "motion-stale" : "motion"
            switch snap.motionPosture {
            case .portrait: return result(.none, "portrait", source)
            case .upsideDown: return result(.rotate180, "upside-down", source)
            case .topEdgeLeft, .topEdgeRight:
                return landscape(snap.motionPosture, source)
            case .unknown: break
            }
        }
        if let snap, snap.devicePosture != .unknown {
            switch snap.devicePosture {
            case .portrait: return result(.none, "portrait", "device")
            case .upsideDown: return result(.rotate180, "upside-down", "device")
            case .topEdgeLeft, .topEdgeRight:
                return landscape(snap.devicePosture, "device")
            case .unknown: break
            }
        }
        return result(.none, "unknown", "none")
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
        // Monotonic + cadence guard. fix10: ~5 fps repeats instead
        // of ~10 — the screen is static by definition here, and
        // each repeat is a full software encode of a canvas frame.
        // 5 fps still cuts ~0.6 s segments on forced keyframes
        // (fix11 0.5 s target; repeat cadence quantizes it).
        guard ptsSeconds > lastRepeatPTSSeconds + 0.18,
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
        // fix7 orientation diagnostics
        var orientationRawValue = -1
        var orientationLabel = "unknown"
        var orientationSource = "none"
        var gravityX: Double = 0
        var gravityY: Double = 0
        var contentRectLabel = "—"
        // fix9: rotation actually applied to frames
        var appliedRotation = "none"
        // fix11: segment publish lag; -999 if none yet (fix13:
        // a real lag can be slightly negative)
        var segmentPublishLagSeconds: Double = -999
    }

    var stats: Stats {
        let video = videoEncoder.stats
        lock.lock()
        let repeats = repeatFrameCount
        let orientationRaw = lastOrientationRawValue
        let orientationLabel = lastOrientationLabel
        let orientationSource = lastOrientationSource
        let gravityX = lastGravityX
        let gravityY = lastGravityY
        let contentRectLabel = lastContentRectLabel
        let appliedRotation = lastRotation.label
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
                     lastEncodeError: video.lastError,
                     orientationRawValue: orientationRaw,
                     orientationLabel: orientationLabel,
                     orientationSource: orientationSource,
                     gravityX: gravityX,
                     gravityY: gravityY,
                     contentRectLabel: contentRectLabel,
                     appliedRotation: appliedRotation,
                     segmentPublishLagSeconds: muxer.publishLagSeconds)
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
            + "\"lastEncodeError\":\(s.lastEncodeError),"
            + "\"orientationRawValue\":\(s.orientationRawValue),"
            + "\"orientation\":\"\(s.orientationLabel)\","
            + "\"orientationSource\":\"\(s.orientationSource)\","
            + "\"gravityX\":\((s.gravityX * 100).rounded() / 100),"
            + "\"gravityY\":\((s.gravityY * 100).rounded() / 100),"
            + "\"contentRect\":\"\(s.contentRectLabel)\","
            + "\"appliedRotation\":\"\(s.appliedRotation)\","
            + "\"segmentPublishLagSeconds\":\((s.segmentPublishLagSeconds * 100).rounded() / 100)"
    }
}

// MARK: - CPU frame rotation (fix7)

extension StreamPipeline {

    /// Rotate a pixel buffer to upright with a manual CPU transpose.
    /// Background-safe (no GPU/Metal/vImage GPU paths). Supports
    /// 32-bit packed formats (BGRA/ARGB/RGBA/ABGR — SCK's default)
    /// and biplanar 420 YCbCr; anything else returns nil and the
    /// caller encodes the unrotated buffer.
    ///
    /// Cost: full-frame transpose, ~3 MP on iPhone 14. Only runs on
    /// frames that pass the 30 fps pre-throttle and only while
    /// sideways. fix10: parallel across cores (concurrentPerform).
    func rotate(_ source: CVPixelBuffer, rotation: FrameRotation) -> CVPixelBuffer? {
        let srcWidth = CVPixelBufferGetWidth(source)
        let srcHeight = CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        let swap = rotation != .rotate180
        let dstWidth = swap ? srcHeight : srcWidth
        let dstHeight = swap ? srcWidth : srcHeight

        guard let dest = pooledBuffer(width: dstWidth, height: dstHeight,
                                      format: format) else { return nil }

        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(dest, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dest, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }

        if CVPixelBufferIsPlanar(source) {
            let planeCount = CVPixelBufferGetPlaneCount(source)
            guard planeCount == CVPixelBufferGetPlaneCount(dest) else { return nil }
            for plane in 0..<planeCount {
                guard let srcBase = CVPixelBufferGetBaseAddressOfPlane(source, plane),
                      let dstBase = CVPixelBufferGetBaseAddressOfPlane(dest, plane)
                else { return nil }
                let pw = CVPixelBufferGetWidthOfPlane(source, plane)
                let ph = CVPixelBufferGetHeightOfPlane(source, plane)
                // Biplanar 420: plane 0 = Y (1 B/px), plane 1 = CbCr (2 B/px).
                let bytesPerPixel = plane == 0 ? 1 : 2
                Self.transpose(srcBase: srcBase,
                               srcRowBytes: CVPixelBufferGetBytesPerRowOfPlane(source, plane),
                               srcWidth: pw, srcHeight: ph,
                               dstBase: dstBase,
                               dstRowBytes: CVPixelBufferGetBytesPerRowOfPlane(dest, plane),
                               bytesPerPixel: bytesPerPixel,
                               rotation: rotation)
            }
            return dest
        }

        // Packed formats: only 32-bit supported.
        switch format {
        case kCVPixelFormatType_32BGRA, kCVPixelFormatType_32ARGB,
             kCVPixelFormatType_32RGBA, kCVPixelFormatType_32ABGR:
            break
        default:
            NSLog("ShadowCast: rotation unsupported for pixel format %d", format)
            return nil
        }
        guard let srcBase = CVPixelBufferGetBaseAddress(source),
              let dstBase = CVPixelBufferGetBaseAddress(dest) else { return nil }
        Self.transpose(srcBase: srcBase,
                       srcRowBytes: CVPixelBufferGetBytesPerRow(source),
                       srcWidth: srcWidth, srcHeight: srcHeight,
                       dstBase: dstBase,
                       dstRowBytes: CVPixelBufferGetBytesPerRow(dest),
                       bytesPerPixel: 4,
                       rotation: rotation)
        return dest
    }

    /// Round-robin pool of destination buffers (4 deep: the encoder
    /// may still be reading recent frames asynchronously, and
    /// frame-repeat retains the latest upright frame — neither may
    /// be overwritten under it). Video-queue only.
    private func pooledBuffer(width: Int, height: Int,
                              format: OSType) -> CVPixelBuffer? {
        let key = "\(width)x\(height)-\(format)"
        if key != rotationPoolKey {
            rotationPool = []
            rotationPoolIndex = 0
            rotationPoolKey = key
        }
        if rotationPool.count < 4 {
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, width, height, format, nil, &buffer)
            guard status == kCVReturnSuccess, let buffer else {
                NSLog("ShadowCast: rotation buffer create failed: %d", status)
                return nil
            }
            rotationPool.append(buffer)
            return buffer
        }
        let buffer = rotationPool[rotationPoolIndex]
        rotationPoolIndex = (rotationPoolIndex + 1) % rotationPool.count
        return buffer
    }

    /// Transpose one plane. Destination dims are srcHeight×srcWidth
    /// for 90° rotations, srcWidth×srcHeight for 180°.
    private static func transpose(srcBase: UnsafeMutableRawPointer, srcRowBytes: Int,
                                  srcWidth: Int, srcHeight: Int,
                                  dstBase: UnsafeMutableRawPointer, dstRowBytes: Int,
                                  bytesPerPixel: Int, rotation: FrameRotation) {
        switch bytesPerPixel {
        case 4:
            transposeTyped(UInt32.self, srcBase: srcBase, srcRowBytes: srcRowBytes,
                           srcWidth: srcWidth, srcHeight: srcHeight,
                           dstBase: dstBase, dstRowBytes: dstRowBytes,
                           rotation: rotation)
        case 2:
            transposeTyped(UInt16.self, srcBase: srcBase, srcRowBytes: srcRowBytes,
                           srcWidth: srcWidth, srcHeight: srcHeight,
                           dstBase: dstBase, dstRowBytes: dstRowBytes,
                           rotation: rotation)
        default:
            transposeTyped(UInt8.self, srcBase: srcBase, srcRowBytes: srcRowBytes,
                           srcWidth: srcWidth, srcHeight: srcHeight,
                           dstBase: dstBase, dstRowBytes: dstRowBytes,
                           rotation: rotation)
        }
    }

    private static func transposeTyped<T>(_ type: T.Type,
                                          srcBase: UnsafeMutableRawPointer, srcRowBytes: Int,
                                          srcWidth: Int, srcHeight: Int,
                                          dstBase: UnsafeMutableRawPointer, dstRowBytes: Int,
                                          rotation: FrameRotation) {
        let srcStride = srcRowBytes / MemoryLayout<T>.size
        let dstStride = dstRowBytes / MemoryLayout<T>.size
        let src = srcBase.assumingMemoryBound(to: T.self)
        let dst = dstBase.assumingMemoryBound(to: T.self)
        // fix10: parallelize across cores. The transpose is ~3 MP
        // of pure memory traffic at 30 fps on High — a real lag
        // contributor single-threaded. Chunks split source rows;
        // destination writes are disjoint per chunk for every
        // rotation (distinct dst columns for 90°, distinct dst
        // rows for 180°), so no synchronization is needed.
        // Background-safe: plain CPU work, no GPU.
        let chunkCount = max(1, min(8, srcHeight / 64))
        DispatchQueue.concurrentPerform(iterations: chunkCount) { chunk in
            let yStart = srcHeight * chunk / chunkCount
            let yEnd = srcHeight * (chunk + 1) / chunkCount
            for y in yStart..<yEnd {
                let srcRow = y * srcStride
                for x in 0..<srcWidth {
                    let dstX: Int
                    let dstY: Int
                    switch rotation {
                    case .clockwise90:
                        dstX = srcHeight - 1 - y
                        dstY = x
                    case .counterClockwise90:
                        dstX = y
                        dstY = srcWidth - 1 - x
                    case .rotate180:
                        dstX = srcWidth - 1 - x
                        dstY = srcHeight - 1 - y
                    case .none:
                        dstX = x
                        dstY = y
                    }
                    dst[dstY * dstStride + dstX] = src[srcRow + x]
                }
            }
        }
    }
}
