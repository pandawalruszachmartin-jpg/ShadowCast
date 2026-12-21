import SwiftUI

/// M1 status UI: capture state, live frame stats, stream URL, preset picker,
/// Start/Stop. Deliberately minimal and dark — diagnostics first, pretty later.
struct ContentView: View {
    @EnvironmentObject private var capture: CaptureManager

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    statusCard
                    presetPicker
                    controls
                    streamInfo
                    footnote
                }
                .padding(20)
            }
        }
        .foregroundColor(.white)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("ShadowCast")
                .font(.largeTitle.bold())
            Text("iPhone → Chromecast mirroring")
                .font(.subheadline)
                .foregroundColor(.gray)
        }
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

            Divider().background(Color.gray.opacity(0.4))

            statRow("Video frames", "\(capture.stats.videoFrames)")
            statRow("Frame rate", String(format: "%.1f fps", capture.stats.framesPerSecond))
            statRow("Frame size", frameSizeText)
            statRow("Audio buffers", "\(capture.stats.audioBuffers)")
            statRow("Mic buffers", "\(capture.stats.microphoneBuffers)")
            statRow("Stream server", capture.streamServer.isRunning ? "Running" : "Stopped")
            statRow("Cast", capture.castManager.state.label)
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

    private var frameSizeText: String {
        let width = capture.stats.frameWidth
        let height = capture.stats.frameHeight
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
        Text("M1 skeleton: capture + stats + stream server. Encoding, HLS segments, and Cast playback land in M2/M3.")
            .font(.caption2)
            .foregroundColor(.gray)
    }
}

#Preview {
    ContentView()
        .environmentObject(CaptureManager())
}
