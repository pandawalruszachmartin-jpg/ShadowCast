import SwiftUI

/// Status UI: capture state, live frame/pipeline stats, Cast button,
/// stream URL, preset picker, Start/Stop. Deliberately minimal and
/// dark — diagnostics first, pretty later.
struct ContentView: View {
    @EnvironmentObject private var capture: CaptureManager
    @ObservedObject private var native = NativeTransport.shared
    @State private var statsExpanded = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    statusCard
                    presetPicker
                    orientationPicker
                    controls
                    nativeTest
                    streamInfo
                    footnote
                }
                .padding(20)
            }
        }
        .foregroundColor(.white)
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("ShadowCast")
                    .font(.largeTitle.bold())
                Text("iPhone → Chromecast mirroring · v\(appVersion)")
                    .font(.subheadline)
                    .foregroundColor(.gray)
            }
            Spacer()
            // Framework Cast button: tap to pick the TV. Works before
            // or after starting mirroring; playback auto-loads once
            // both are ready.
            CastButtonView()
                .frame(width: 44, height: 44)
        }
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Circle()
                    .fill(statusColor)
                    .frame(width: 10, height: 10)
                Text(capture.state.label)
                    .font(.headline)
                Spacer()
                if let startedAt = capture.stats.startedAt, capture.isCapturing {
                    Text(startedAt, style: .timer)
                        .font(.headline.monospacedDigit())
                        .foregroundColor(.gray)
                }
            }

            DisclosureGroup(isExpanded: $statsExpanded) {
                VStack(alignment: .leading, spacing: 10) {
                Divider().background(Color.gray.opacity(0.4))

                statRow("Video frames", "\(capture.stats.videoFrames)")
                statRow("Frame rate", String(format: "%.1f fps", capture.stats.framesPerSecond))
                statRow("Frame size", frameSizeText)
                statRow("Orientation", orientationText)
                statRow("Content rect", capture.stats.contentRectLabel)
                statRow("Audio buffers", "\(capture.stats.audioBuffers)")
                statRow("Mic buffers", "\(capture.stats.microphoneBuffers)")
                statRow("Encoded video", "\(capture.stats.encodedVideoFrames) frames")
                statRow("Encode rate", String(format: "%.1f fps", capture.stats.encodedFramesPerSecond))
                statRow("Encoded size", encodedSizeText)
                statRow("Encoder", encoderText)
                statRow("Encoded audio", "\(capture.stats.encodedAudioFrames) frames")
                statRow("HLS segments", "\(capture.stats.segmentsProduced) made · \(capture.stats.segmentsBuffered) buffered")
                statRow("Segment rate", String(format: "%.2f /s", capture.stats.segmentRatePerSecond))
                statRow("Last segment", lastSegmentText)
                statRow("Last EXTINF", String(format: "%.2f s", capture.stats.lastSegmentDuration))
                statRow("Publish lag", publishLagText)
                statRow("Discontinuities", "\(capture.stats.discontinuityCount)")
                statRow("Playlist seq", "\(capture.stats.mediaSequence)")
                statRow("Repeat frames", "\(capture.stats.repeatFrames)")
                statRow("Audio buffers/s", String(format: "%.1f", capture.stats.audioBuffersPerSecond))
                statRow("Stream server", capture.streamServer.isRunning ? "Running" : "Stopped")
                statRow("Cast", capture.castManager.state.label)
                statRow("Cast loads", "\(capture.stats.castLoadCount)")
                statRow("Receiver lag", receiverLagText)
                if let castError = capture.stats.lastCastError {
                    HStack(alignment: .top) {
                        Text("Cast load error").foregroundColor(.gray)
                        Spacer()
                        Text(castError)
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.red)
                            .multilineTextAlignment(.trailing)
                    }
                    .font(.subheadline)
                }
                statRow("App state", capture.stats.appState)
                statRow("Keepalive", keepAliveText)
                if let streamError = capture.stats.lastStreamError {
                    HStack(alignment: .top) {
                        Text("Stream error").foregroundColor(.gray)
                        Spacer()
                        Text(streamError)
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.red)
                            .multilineTextAlignment(.trailing)
                    }
                    .font(.subheadline)
                }
                }
            } label: {
                Text("Stats")
                    .font(.headline)
                    .foregroundColor(.white)
            }
            .accentColor(.gray)
        }
        .padding(16)
        .background(Color.white.opacity(0.06))
        .cornerRadius(16)
    }

    private var statusColor: Color {
        switch capture.state {
        case .capturing: return .green
        case .presentingPicker, .stopping: return .yellow
        case .failed: return .red
        case .idle: return .gray
        }
    }

    private var encoderText: String {
        var text = "\(capture.stats.encoderMode) · resets \(capture.stats.encoderResets)"
        if capture.stats.lastEncodeError != 0 {
            text += " · err \(capture.stats.lastEncodeError)"
        }
        return text
    }

    private var orientationText: String {
        let g = String(format: "g(%.2f, %.2f)",
                       capture.stats.gravityX, capture.stats.gravityY)
        return "\(capture.stats.orientationLabel) · \(capture.stats.orientationSource) · rot \(capture.stats.appliedRotation) · \(g)"
    }

    private var orientationPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Orientation")
                .font(.headline)
            Picker("Orientation", selection: $capture.orientationOverride) {
                ForEach(StreamPipeline.OrientationOverride.allCases) { override in
                    Text(override.displayName).tag(override)
                }
            }
            .pickerStyle(.segmented)
            Text("Auto detects rotation. Land L / Land R force a sideways direction if detection fails.")
                .font(.caption)
                .foregroundColor(.gray)
        }
    }

    private var keepAliveText: String {
        if !capture.stats.keepAliveActive { return "Off" }
        return capture.stats.keepAlivePlaying
            ? "Active · playing"
            : "Active · NOT playing"
    }

    private var publishLagText: String {
        // fix13: a healthy lag can be slightly negative (segment
        // closed a hair before its wall-mapped content end), so
        // "no data yet" is the -999 sentinel, not any negative.
        let lag = capture.stats.segmentPublishLagSeconds
        return lag <= -999 ? "—" : String(format: "%.2f s", lag)
    }

    private var receiverLagText: String {
        // fix14: show true delay (our stream clock) first; the
        // receiver's self-reported lag under-reads badly.
        let lag = capture.stats.receiverLagSeconds
        let trueDelay = capture.stats.trueDelaySeconds
        let seeks = capture.stats.castDriftSeekCount
        let trueText = trueDelay <= -999 ? "—" : String(format: "%.1f s", trueDelay)
        let lagText = lag < 0 ? "—" : String(format: "%.1f s", lag)
        return "true \(trueText) · reported \(lagText) · seeks \(seeks)"
    }

    private var lastSegmentText: String {
        let age = capture.stats.lastSegmentAgeSeconds
        return age < 0 ? "—" : String(format: "%.1f s ago", age)
    }

    private var frameSizeText: String {
        let width = capture.stats.frameWidth
        let height = capture.stats.frameHeight
        return (width > 0 && height > 0) ? "\(width)×\(height)" : "—"
    }

    private var encodedSizeText: String {
        let width = capture.stats.encodedWidth
        let height = capture.stats.encodedHeight
        return (width > 0 && height > 0) ? "\(width)×\(height)" : "—"
    }

    private func statRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundColor(.gray)
            Spacer()
            Text(value).font(.body.monospacedDigit())
        }
        .font(.subheadline)
    }

    private var presetPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Quality")
                .font(.headline)
            Picker("Quality", selection: $capture.preset) {
                ForEach(QualityPreset.allCases) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }
            .pickerStyle(.segmented)
            .disabled(capture.isCapturing || capture.isBusy)
            Text(capture.preset.summary)
                .font(.caption)
                .foregroundColor(.gray)
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Button {
                capture.startMirroring()
            } label: {
                Label("Start Mirroring", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .background(Color.blue)
            .cornerRadius(14)
            .disabled(capture.isCapturing || capture.isBusy)
            .opacity((capture.isCapturing || capture.isBusy) ? 0.4 : 1)

            Button {
                capture.stopMirroring()
            } label: {
                Label("Stop", systemImage: "stop.fill")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .background(Color.white.opacity(0.12))
            .cornerRadius(14)
            .disabled(!capture.isCapturing && capture.state != .presentingPicker)
            .opacity((!capture.isCapturing && capture.state != .presentingPicker) ? 0.4 : 1)
        }
        .font(.headline)
    }

    private var nativeTest: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Button {
                    native.startTest()
                } label: {
                    Label("Native TV Connect", systemImage: "bolt.fill")
                        .padding(.vertical, 10).padding(.horizontal, 14)
                }
                .background(Color.white.opacity(0.12)).cornerRadius(12)
                Button { native.stop() } label: { Text("Stop Test") }
                    .foregroundColor(.gray)
            }
            Text("M6 native receiver: \(native.status)")
                .font(.caption).foregroundColor(.gray)
        }
    }

    private var streamInfo: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Stream URL")
                .font(.headline)
            if let url = capture.streamServer.streamURL {
                Text(url.absoluteString)
                    .font(.caption.monospaced())
                    .foregroundColor(.cyan)
                    .textSelection(.enabled)
            } else {
                Text("Starts with mirroring. The Chromecast will pull this URL.")
                    .font(.caption)
                    .foregroundColor(.gray)
            }
            if let error = capture.streamServer.lastError {
                Text("Server error: \(error)")
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
    }

    private var footnote: some View {
        Text("How to mirror: Start Mirroring → confirm the system picker → tap the Cast button (top right) and pick your TV. Picture appears in a few seconds; expect roughly 4–6 s of delay. Leaving the app is fine — mirroring keeps running.")
            .font(.caption2)
            .foregroundColor(.gray)
    }
}

#Preview {
    ContentView()
        .environmentObject(CaptureManager())
}
