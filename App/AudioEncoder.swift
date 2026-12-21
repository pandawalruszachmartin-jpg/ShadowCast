import AVFoundation
import CoreMedia
import Foundation

/// AAC-LC audio encoder (M2).
///
/// Input: app-audio PCM sample buffers from ScreenCaptureKit (configured
/// for 48 kHz stereo; whatever PCM layout actually arrives — float32 or
/// int16, interleaved or planar, mono or stereo — is normalized here).
/// Output: raw AAC-LC frames, 48 kHz stereo, preset bitrate. The TS
/// muxer adds ADTS headers.
///
/// Timeline & silence-fill: the encoder owns a continuous audio timeline
/// anchored at the first buffer's PTS. Output frame N gets
/// PTS = anchor + N * 1024/48000. If incoming buffers gap (app audio
/// stops, call-app silence caveat, etc.), silent PCM is encoded to fill
/// the hole so the audio track never stalls the muxer or the receiver.
/// `fillSilence(untilSeconds:)` lets the pipeline keep the track alive
/// even when no audio buffers arrive at all — the stream always has an
/// audio track, which HLS players strongly prefer.
///
/// Threading: encode() runs on the audio sample queue, fillSilence on
/// the main-actor stats timer. All state is lock-protected; encoded
/// frames are emitted outside the lock.
final class AudioEncoder {

    struct EncodedFrame {
        /// Raw AAC-LC frame (muxer adds the ADTS header).
        let data: Data
        let presentationTime: CMTime
    }

    static let outputSampleRate = 48_000.0
    static let framesPerPacket = 1024

    private let lock = NSLock()
    private var preset: QualityPreset = .balanced
    private var running = false
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var inputSampleRate = 48_000.0
    /// Interleaved stereo float32 PCM waiting to be encoded.
    private var pcmQueue: [Float] = []
    private var pcmHead = 0   // frame offset into pcmQueue
    /// Host-clock seconds anchoring output frame 0.
    private var anchorSeconds: Double?
    /// Total input frames accepted (real + silence), input-rate domain.
    private var inputFramesAccepted: Int64 = 0
    private var outputFramesEmitted: Int64 = 0
    private var encodedCount = 0
    private var loggedUnsupportedFormat = false

    /// Called for each encoded AAC frame (audio queue or timer thread).
    var onEncodedFrame: ((EncodedFrame) -> Void)?

    // MARK: - Lifecycle

    func configure(preset: QualityPreset) {
        lock.lock()
        self.preset = preset
        lock.unlock()
    }

    func start() {
        lock.lock()
        running = true
        converter = nil
        inputFormat = nil
        pcmQueue.removeAll()
        pcmHead = 0
        anchorSeconds = nil
        inputFramesAccepted = 0
        outputFramesEmitted = 0
        encodedCount = 0
        loggedUnsupportedFormat = false
        lock.unlock()
    }

    func stop() {
        lock.lock()
        running = false
        converter = nil
        inputFormat = nil
        pcmQueue.removeAll()
        pcmHead = 0
        anchorSeconds = nil
        lock.unlock()
    }

    var encodedFrameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return encodedCount
    }

    var hasStarted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return anchorSeconds != nil
    }

    // MARK: - Input (audio sample queue)

    func encode(sampleBuffer: CMSampleBuffer) {
        guard let extracted = Self.extractPCM(sampleBuffer) else {
            lock.lock()
            if !loggedUnsupportedFormat {
                loggedUnsupportedFormat = true
                NSLog("ShadowCast: unsupported audio sample format, dropping buffers")
            }
            lock.unlock()
            return
        }
        let ptsSeconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        guard ptsSeconds.isFinite else { return }

        var frames: [EncodedFrame] = []
        lock.lock()
        if running {
            if anchorSeconds == nil {
                anchorSeconds = ptsSeconds
                inputSampleRate = extracted.sampleRate
                makeConverterLocked()
            }
            // Gap / overlap handling against the continuous timeline.
            var pcm = extracted.interleavedStereo
            let expected = expectedNextInputSecondsLocked()
            let delta = ptsSeconds - expected
            if delta > 0.15 {
                // Fill the hole with silence (capped; a multi-second gap
                // means something restarted — re-anchor instead).
                if delta <= 5.0 {
                    appendSilenceLocked(frames: Int(delta * inputSampleRate))
                } else if let anchor = anchorSeconds {
                    anchorSeconds = anchor + delta
                }
            } else if delta < -0.05 {
                // Buffer overlaps audio we already filled: skip the
                // overlapping head so the timeline stays continuous.
                let skipFrames = min(pcm.count / 2, Int(-delta * inputSampleRate))
                if skipFrames > 0 {
                    pcm.removeFirst(skipFrames * 2)
                }
            }
            appendPCMLocked(pcm)
            frames = drainConverterLocked()
        }
        lock.unlock()
        for frame in frames { onEncodedFrame?(frame) }
    }

    /// Keep the audio track alive when no buffers are arriving. Called
    /// periodically by the pipeline with the latest video PTS. If audio
    /// never started, the track is anchored at `startSecondsIfNeeded`
    /// (the first video frame's PTS) as pure silence until real audio
    /// shows up.
    func fillSilence(startSecondsIfNeeded: Double, untilSeconds: Double) {
        var frames: [EncodedFrame] = []
        lock.lock()
        if running {
            if anchorSeconds == nil {
                anchorSeconds = startSecondsIfNeeded
                inputSampleRate = Self.outputSampleRate
                makeConverterLocked()
            }
            let expected = expectedNextInputSecondsLocked()
            let gap = untilSeconds - expected
            if gap > 0.25 {
                // Fill to slightly behind the video edge; real buffers
                // arriving later overlap-trim against this.
                appendSilenceLocked(frames: Int((gap - 0.1) * inputSampleRate))
                frames = drainConverterLocked()
            }
        }
        lock.unlock()
        for frame in frames { onEncodedFrame?(frame) }
    }

    // MARK: - Internals (lock held)

    private func expectedNextInputSecondsLocked() -> Double {
        guard let anchor = anchorSeconds else { return 0 }
        return anchor + Double(inputFramesAccepted) / inputSampleRate
    }

    private func appendPCMLocked(_ interleavedStereo: [Float]) {
        pcmQueue.append(contentsOf: interleavedStereo)
        inputFramesAccepted += Int64(interleavedStereo.count / 2)
    }

    private func appendSilenceLocked(frames: Int) {
        guard frames > 0 else { return }
        pcmQueue.append(contentsOf: [Float](repeating: 0, count: frames * 2))
        inputFramesAccepted += Int64(frames)
    }

    private var queuedFramesLocked: Int {
        pcmQueue.count / 2 - pcmHead
    }

    private func makeConverterLocked() {
        guard let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                           sampleRate: inputSampleRate,
                                           channels: 2,
                                           interleaved: false) else {
            return
        }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Self.outputSampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0)
        guard let outFormat = AVAudioFormat(streamDescription: &asbd),
              let newConverter = AVAudioConverter(from: inFormat, to: outFormat) else {
            NSLog("ShadowCast: could not create AAC converter")
            return
        }
        newConverter.bitRate = preset.audioBitrate
        inputFormat = inFormat
        converter = newConverter
    }

    /// Pull encoded packets out of the converter while enough PCM is
    /// queued. Each output packet is one AAC frame (1024 samples).
    private func drainConverterLocked() -> [EncodedFrame] {
        guard let converter, let inputFormat, let anchor = anchorSeconds else { return [] }
        var emitted: [EncodedFrame] = []

        // Compact the queue occasionally so it doesn't grow forever.
        if pcmHead > 48_000 {
            pcmQueue.removeFirst(pcmHead * 2)
            pcmHead = 0
        }

        var iterations = 0
        while queuedFramesLocked >= Self.framesPerPacket && iterations < 64 {
            iterations += 1
            let outBuffer = AVAudioCompressedBuffer(
                format: converter.outputFormat,
                packetCapacity: 4,
                maximumPacketSize: 4096)

            var conversionError: NSError?
            let status = converter.convert(to: outBuffer, error: &conversionError) { [self] _, outStatus in
                // Input block: hand over up to 4096 queued frames.
                let available = self.queuedFramesLocked
                if available <= 0 {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                let framesToGive = min(available, 4096)
                guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat,
                                                       frameCapacity: AVAudioFrameCount(framesToGive)),
                      let channelData = pcmBuffer.floatChannelData else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                pcmBuffer.frameLength = AVAudioFrameCount(framesToGive)
                let base = self.pcmHead * 2
                for i in 0..<framesToGive {
                    channelData[0][i] = self.pcmQueue[base + i * 2]
                    channelData[1][i] = self.pcmQueue[base + i * 2 + 1]
                }
                self.pcmHead += framesToGive
                outStatus.pointee = .haveData
                return pcmBuffer
            }

            if let conversionError {
                NSLog("ShadowCast: AAC conversion error: %@", conversionError.localizedDescription)
                break
            }
            if outBuffer.packetCount > 0, let descriptions = outBuffer.packetDescriptions {
                for packetIndex in 0..<Int(outBuffer.packetCount) {
                    let description = descriptions[packetIndex]
                    let start = Int(description.mStartOffset)
                    let size = Int(description.mDataByteSize)
                    guard size > 0 else { continue }
                    let data = Data(bytes: outBuffer.data.advanced(by: start), count: size)
                    let pts = anchor + Double(outputFramesEmitted)
                        * Double(Self.framesPerPacket) / Self.outputSampleRate
                    emitted.append(EncodedFrame(
                        data: data,
                        presentationTime: CMTime(seconds: pts, preferredTimescale: 48_000)))
                    outputFramesEmitted += 1
                    encodedCount += 1
                }
            }
            if status == .inputRanDry || status == .error || outBuffer.packetCount == 0 {
                break
            }
        }
        return emitted
    }

    // MARK: - PCM extraction

    struct ExtractedPCM {
        let interleavedStereo: [Float]
        let sampleRate: Double
    }

    /// Normalize a ScreenCaptureKit audio sample buffer to interleaved
    /// stereo float32. Handles float32/int16, interleaved/planar,
    /// mono/stereo. Returns nil for anything else.
    static func extractPCM(_ sampleBuffer: CMSampleBuffer) -> ExtractedPCM? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)
        else { return nil }
        let asbd = asbdPointer.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate > 0,
              asbd.mChannelsPerFrame >= 1 else { return nil }
        let channels = Int(asbd.mChannelsPerFrame)
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isNonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let bitsPerChannel = Int(asbd.mBitsPerChannel)
        guard (isFloat && bitsPerChannel == 32) || (!isFloat && bitsPerChannel == 16) else {
            return nil
        }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return nil }

        let bufferListRaw = UnsafeMutableRawPointer.allocate(
            byteCount: AudioBufferList.sizeInBytes(maximumBuffers: 2),
            alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { bufferListRaw.deallocate() }
        let bufferList = UnsafeMutableAudioBufferListPointer(
            bufferListRaw.assumingMemoryBound(to: AudioBufferList.self))
        var retainedBlockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: bufferList.unsafeMutablePointer,
            bufferListSize: AudioBufferList.sizeInBytes(maximumBuffers: 2),
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: &retainedBlockBuffer)
        guard status == noErr else { return nil }

        func sample(bufferIndex: Int, frame: Int, channel: Int) -> Float {
            let buffer = bufferList[bufferIndex]
            guard let data = buffer.mData else { return 0 }
            if isFloat {
                let pointer = data.assumingMemoryBound(to: Float.self)
                if isNonInterleaved {
                    return pointer[frame]
                }
                return pointer[frame * channels + channel]
            } else {
                let pointer = data.assumingMemoryBound(to: Int16.self)
                let value = isNonInterleaved ? pointer[frame] : pointer[frame * channels + channel]
                return Float(value) / 32768.0
            }
        }

        var interleaved = [Float]()
        interleaved.reserveCapacity(frameCount * 2)
        for frame in 0..<frameCount {
            let left: Float
            let right: Float
            if isNonInterleaved {
                left = sample(bufferIndex: 0, frame: frame, channel: 0)
                right = channels >= 2 && bufferList.count >= 2
                    ? sample(bufferIndex: 1, frame: frame, channel: 1)
                    : left
            } else {
                left = sample(bufferIndex: 0, frame: frame, channel: 0)
                right = channels >= 2 ? sample(bufferIndex: 0, frame: frame, channel: 1) : left
            }
            interleaved.append(left)
            interleaved.append(right)
        }
        return ExtractedPCM(interleavedStereo: interleaved, sampleRate: asbd.mSampleRate)
    }
}
