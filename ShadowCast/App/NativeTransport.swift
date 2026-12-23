import Foundation
import Network

/// M6.0 skeleton: browse for _shadowcast._tcp (ShadowCast TV app on
/// the GZRNL), connect, and send test packets. Packet format:
/// [type:1][ptsUs:8 BE][flags:1][length:4 BE][payload]
/// M6.1 replaces test packets with real H.264 access units.
@MainActor
final class NativeTransport: ObservableObject {
    static let shared = NativeTransport()
    /// M6.1: true when connected; read from encoder queue.
    nonisolated(unsafe) var isConnected = false
    nonisolated(unsafe) private var videoConnection: NWConnection?
    nonisolated(unsafe) private(set) var sentVideoFrames = 0
    @Published private(set) var status = "idle"
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var testTimer: DispatchSourceTimer?
    private var packetCount = 0

    func startTest() {
        stop()
        status = "browsing _shadowcast._tcp…"
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjour(type: "_shadowcast._tcp", domain: nil), using: params)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, let result = results.first else { return }
            Task { @MainActor in self.connect(to: result.endpoint) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                Task { @MainActor in self?.status = "browse failed: \(error)" }
            }
        }
        browser.start(queue: .main)
    }

    private func connect(to endpoint: NWEndpoint) {
        browser?.cancel()
        browser = nil
        status = "connecting…"
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        let conn = NWConnection(to: endpoint, using: params)
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    self.status = "connected (native video ready)"
                    self.videoConnection = conn
                    self.isConnected = true
                case .failed(let error):
                    self.status = "connect failed: \(error)"
                case .cancelled:
                    self.status = "disconnected"
                default:
                    break
                }
            }
        }
        conn.start(queue: .main)
    }

    private func startTestPackets() {
        packetCount = 0
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: 0.1, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            Task { @MainActor in self?.sendTestPacket() }
        }
        timer.resume()
        testTimer = timer
    }

    private func sendTestPacket() {
        guard let connection else { return }
        packetCount += 1
        let payload = Data(repeating: 0xAB, count: 1024)
        var packet = Data()
        packet.append(0) // type 0 = test
        var pts = Int64(packetCount * 100_000).bigEndian
        withUnsafeBytes(of: &pts) { packet.append(contentsOf: $0) }
        packet.append(0) // flags
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { packet.append(contentsOf: $0) }
        packet.append(payload)
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            if let error {
                Task { @MainActor in self?.status = "send failed: \(error)" }
            }
        })
        if packetCount % 10 == 0 {
            status = "connected, sent \(packetCount) test packets"
        }
    }

    /// M6.1: send one Annex B access unit. Called from the encoder
    /// callback queue; drops silently when not connected.
    nonisolated func sendVideo(data: Data, ptsUs: Int64, isKeyframe: Bool) {
        guard isConnected, let connection = videoConnection else { return }
        var packet = Data()
        packet.reserveCapacity(data.count + 14)
        packet.append(1) // type 1 = video
        var pts = ptsUs.bigEndian
        withUnsafeBytes(of: &pts) { packet.append(contentsOf: $0) }
        packet.append(isKeyframe ? 1 : 0)
        var len = UInt32(data.count).bigEndian
        withUnsafeBytes(of: &len) { packet.append(contentsOf: $0) }
        packet.append(data)
        sentVideoFrames += 1
        connection.send(content: packet, completion: .contentProcessed { _ in })
    }

    /// M6.2: send one raw AAC-LC frame (48 kHz stereo).
    nonisolated func sendAudio(data: Data, ptsUs: Int64) {
        guard isConnected, let connection = videoConnection else { return }
        var packet = Data()
        packet.reserveCapacity(data.count + 14)
        packet.append(2) // type 2 = audio
        var pts = ptsUs.bigEndian
        withUnsafeBytes(of: &pts) { packet.append(contentsOf: $0) }
        packet.append(0)
        var len = UInt32(data.count).bigEndian
        withUnsafeBytes(of: &len) { packet.append(contentsOf: $0) }
        packet.append(data)
        connection.send(content: packet, completion: .contentProcessed { _ in })
    }

    func stop() {
        isConnected = false
        videoConnection = nil
        testTimer?.cancel()
        testTimer = nil
        browser?.cancel()
        browser = nil
        connection?.cancel()
        connection = nil
        status = "idle"
    }
}
