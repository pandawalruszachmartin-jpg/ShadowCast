import Foundation
import Network

/// Tiny HTTP server that serves the live HLS stream to the Chromecast.
///
/// The Cast model is pull-based: the TV fetches
/// `http://<iphone-ip>:<port>/<token>/live.m3u8` itself (proven in M0
/// against the GZRNL with a desktop-served stream). The token in the path
/// keeps random devices on the LAN from guessing the stream URL; the server
/// only runs while mirroring.
///
/// Routes:
///   GET /<token>/live.m3u8      live playlist (no-cache, CORS *)
///   GET /<token>/seg_00000.ts   MPEG-TS segments from the muxer ring buffer
///   GET /status                 JSON diagnostics
///   GET /                       plain-text hello
///
/// Playlist/segments come from the TSMuxer via the provider closures
/// (wired in CaptureManager). NWListener, HTTP/1.1 responses,
/// keep-alive off (Connection: close), request logging via NSLog.
@MainActor
final class StreamServer: ObservableObject {

    @Published private(set) var isRunning = false
    @Published private(set) var streamURL: URL?
    @Published private(set) var lastError: String?

    let port: UInt16
    let token: String

    /// Segment/playlist providers, wired to the TSMuxer.
    /// Called on the server's network queue; must be thread-safe.
    /// Set once before start(); nonisolated(unsafe) because the network
    /// queue reads them outside the main actor.
    nonisolated(unsafe) var playlistProvider: (() -> String)?
    nonisolated(unsafe) var segmentProvider: ((Int) -> Data?)?
    /// Extra JSON fields (no braces) for /status diagnostics.
    nonisolated(unsafe) var statusProvider: (() -> String)?

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "shadowcast.http", qos: .userInitiated)

    init(port: UInt16 = 8765) {
        self.port = port
        // Short random token, regenerated per app launch.
        self.token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
    }

    // MARK: - Lifecycle

    func start() {
        guard listener == nil else { return }
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let newListener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
            newListener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            newListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.lastError = nil
                        if let ip = Self.lanIPv4Address() {
                            self.streamURL = URL(string: "http://\(ip):\(self.port)/\(self.token)/live.m3u8")
                        }
                    case .failed(let error):
                        self.isRunning = false
                        self.lastError = error.localizedDescription
                    case .cancelled:
                        self.isRunning = false
                        self.streamURL = nil
                    default:
                        break
                    }
                }
            }
            listener = newListener
            newListener.start(queue: queue)
        } catch {
            lastError = error.localizedDescription
            isRunning = false
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        streamURL = nil
    }

    // MARK: - Connection handling (network queue)

    private nonisolated func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    private nonisolated func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }

            // Wait for the end of the HTTP headers.
            if buffer.range(of: Data("\r\n\r\n".utf8)) == nil && !isComplete && error == nil {
                if buffer.count < 128 * 1024 {
                    self.receiveRequest(on: connection, buffer: buffer)
                    return
                }
            }
            self.respond(to: buffer, on: connection)
        }
    }

    private nonisolated func respond(to requestData: Data, on connection: NWConnection) {
        let request = String(decoding: requestData, as: UTF8.self)
        let firstLine = request.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
        let parts = firstLine.split(separator: " ")
        let method = parts.count > 0 ? String(parts[0]) : "GET"
        let rawPath = parts.count > 1 ? String(parts[1]) : "/"
        let path = rawPath.split(separator: "?").first.map(String.init) ?? "/"

        NSLog("ShadowCast HTTP: %@ %@", method, path)

        let response: Data
        if method == "OPTIONS" {
            response = Self.httpResponse(status: "204 No Content", contentType: "text/plain", body: Data())
        } else if path == "/" {
            response = Self.httpResponse(status: "200 OK", contentType: "text/plain",
                                         body: Data("ShadowCast stream server\n".utf8))
        } else if path == "/status" {
            response = Self.httpResponse(status: "200 OK", contentType: "application/json",
                                         body: Data(statusJSON().utf8))
        } else if path == "/\(token)/live.m3u8" {
            let playlist = playlistProvider?() ?? Self.placeholderPlaylist
            response = Self.httpResponse(status: "200 OK",
                                         contentType: "application/vnd.apple.mpegurl",
                                         body: Data(playlist.utf8),
                                         noCache: true)
        } else if let sequence = segmentSequence(from: path) {
            if let segment = segmentProvider?(sequence) {
                response = Self.httpResponse(status: "200 OK", contentType: "video/mp2t",
                                             body: segment, noCache: true)
            } else {
                response = Self.httpResponse(status: "404 Not Found", contentType: "text/plain",
                                             body: Data("segment not available yet\n".utf8))
            }
        } else {
            response = Self.httpResponse(status: "404 Not Found", contentType: "text/plain",
                                         body: Data("not found\n".utf8))
        }

        // HEAD gets headers only (Content-Length still describes the
        // body a GET would return).
        var wireData = response
        if method == "HEAD",
           let headerEnd = response.range(of: Data("\r\n\r\n".utf8)) {
            wireData = response[..<headerEnd.upperBound]
        }
        connection.send(content: wireData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// Parse `/<token>/seg_00123.ts` → 123, else nil.
    private nonisolated func segmentSequence(from path: String) -> Int? {
        let prefix = "/\(token)/seg_"
        guard path.hasPrefix(prefix), path.hasSuffix(".ts") else { return nil }
        let digits = path.dropFirst(prefix.count).dropLast(3)
        return Int(digits)
    }

    private nonisolated func statusJSON() -> String {
        let playlist = playlistProvider?() ?? ""
        let segmentLines = playlist.split(separator: "\n").filter { $0.hasSuffix(".ts") }.count
let extra = statusProvider?() ?? ""
        let extraField = extra.isEmpty ? "" : "," + extra
        return "{\"app\":\"ShadowCast\",\"streaming\":\(segmentProvider != nil),\"segmentsInPlaylist\":\(segmentLines),\"playlist\":\"/\(token)/live.m3u8\"\(extraField)}"
    }

    // MARK: - Helpers

    private nonisolated static func httpResponse(status: String,
                                                 contentType: String,
                                                 body: Data,
                                                 noCache: Bool = false) -> Data {
        var headers = "HTTP/1.1 \(status)\r\n"
        headers += "Content-Type: \(contentType)\r\n"
        headers += "Content-Length: \(body.count)\r\n"
        headers += "Access-Control-Allow-Origin: *\r\n"
        headers += "Access-Control-Allow-Methods: GET, HEAD, OPTIONS\r\n"
        headers += "Access-Control-Allow-Headers: *\r\n"
        // fix11: Date header helps the receiver/Shaka align its
        // wall clock with our PROGRAM-DATE-TIME live edge.
        headers += "Date: \(Self.httpDateFormatter.string(from: Date()))\r\n"
        if noCache {
            headers += "Cache-Control: no-store, no-cache, must-revalidate\r\n"
            headers += "Pragma: no-cache\r\n"
            headers += "Expires: 0\r\n"
        }
        headers += "Connection: close\r\n\r\n"
        var data = Data(headers.utf8)
        data.append(body)
        return data
    }

    /// RFC 1123 GMT date for the HTTP Date header.
    private nonisolated static let httpDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    /// Fallback if no provider is wired: a valid live playlist with
    /// nothing to play yet.
    private nonisolated static let placeholderPlaylist = """
    #EXTM3U
    #EXT-X-VERSION:6
    #EXT-X-TARGETDURATION:1
    #EXT-X-MEDIA-SEQUENCE:0
    #EXT-X-INDEPENDENT-SEGMENTS

    """

    /// This device's Wi-Fi IPv4 address (en0), or nil if not on Wi-Fi.
    /// The Chromecast needs an IP literal — it does not resolve `.local`
    /// mDNS names for media URLs.
    nonisolated static func lanIPv4Address() -> String? {
        var address: String?
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }

        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let interface = current.pointee
            if interface.ifa_addr.pointee.sa_family == UInt8(AF_INET),
               String(cString: interface.ifa_name) == "en0" {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(interface.ifa_addr,
                               socklen_t(interface.ifa_addr.pointee.sa_len),
                               &hostname, socklen_t(hostname.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    address = String(cString: hostname)
                }
            }
            pointer = interface.ifa_next
        }
        return address
    }
}
