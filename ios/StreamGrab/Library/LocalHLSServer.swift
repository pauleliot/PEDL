import Foundation
import Network

/// Mini serveur HTTP en boucle locale (127.0.0.1) qui sert les dossiers HLS téléchargés :
/// AVPlayer ne lit pas un HLS depuis des fichiers locaux, mais le lit très bien en HTTP,
/// y compris sans réseau. Ne sert que le contenu de `HLSSegmentDownloader.offlineRoot`.
final class LocalHLSServer {
    static let shared = LocalHLSServer()

    private let queue = DispatchQueue(label: "com.streamgrab.localhls")
    private var listener: NWListener?
    private var port: UInt16 = 0

    /// URL de lecture d'un dossier téléchargé (démarre le serveur si besoin).
    func playbackURL(for directory: URL) async throws -> URL {
        let port = try await start()
        let rel = directory.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? directory.lastPathComponent
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(rel)/master.m3u8") else { throw URLError(.badURL) }
        return url
    }

    private func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            queue.async {
                if let l = self.listener, case .ready = l.state, self.port != 0 {
                    cont.resume(returning: self.port)
                    return
                }
                self.listener?.cancel()
                do {
                    let params = NWParameters.tcp
                    params.requiredInterfaceType = .loopback
                    params.allowLocalEndpointReuse = true
                    let l = try NWListener(using: params)
                    var resumed = false
                    l.stateUpdateHandler = { [weak self] state in
                        switch state {
                        case .ready:
                            self?.port = l.port?.rawValue ?? 0
                            if !resumed { resumed = true; cont.resume(returning: self?.port ?? 0) }
                        case .failed(let error):
                            self?.listener = nil
                            self?.port = 0
                            if !resumed { resumed = true; cont.resume(throwing: error) }
                        case .cancelled:
                            if self?.listener === l { self?.listener = nil; self?.port = 0 }
                            if !resumed { resumed = true; cont.resume(throwing: CancellationError()) }
                        default:
                            break
                        }
                    }
                    l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
                    self.listener = l
                    l.start(queue: self.queue)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    // MARK: HTTP

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self)
                self.respond(conn, head: head)
            } else if isComplete || error != nil || buf.count > 64 * 1024 {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buf)
            }
        }
    }

    private func respond(_ conn: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { return send(conn, status: "400 Bad Request", headers: [:], body: Data()) }
        let method = String(parts[0])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var path = String(parts[1])
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        path = path.removingPercentEncoding ?? path

        let root = HLSSegmentDownloader.offlineRoot.standardizedFileURL
        let file = root.appendingPathComponent(path).standardizedFileURL
        var isDir: ObjCBool = false
        guard file.path.hasPrefix(root.path + "/"),
              FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue,
              let handle = try? FileHandle(forReadingFrom: file) else {
            return send(conn, status: "404 Not Found", headers: [:], body: Data())
        }
        defer { try? handle.close() }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0

        var status = "200 OK"
        var start: Int64 = 0
        var end: Int64 = max(0, size - 1)
        var extra: [String: String] = [:]
        if let range = headers["range"], range.hasPrefix("bytes=") {
            let spec = range.dropFirst(6).split(separator: ",").first ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2 {
                if bounds[0].isEmpty, let suffix = Int64(bounds[1]) {
                    start = max(0, size - suffix)
                } else {
                    start = Int64(bounds[0]) ?? 0
                    if let e = Int64(bounds[1]) { end = min(e, size - 1) }
                }
            }
            guard start <= end, start < size else {
                return send(conn, status: "416 Range Not Satisfiable", headers: ["Content-Range": "bytes */\(size)"], body: Data())
            }
            status = "206 Partial Content"
            extra["Content-Range"] = "bytes \(start)-\(end)/\(size)"
        }
        let length = size == 0 ? 0 : end - start + 1
        var body = Data()
        if method != "HEAD", length > 0 {
            try? handle.seek(toOffset: UInt64(start))
            body = (try? handle.read(upToCount: Int(length))) ?? Data()
        }
        extra["Content-Type"] = Self.contentType(file.pathExtension)
        extra["Content-Length"] = String(length)
        extra["Accept-Ranges"] = "bytes"
        send(conn, status: status, headers: extra, body: method == "HEAD" ? Data() : body)
    }

    private func send(_ conn: NWConnection, status: String, headers: [String: String], body: Data) {
        var head = "HTTP/1.1 \(status)\r\nConnection: close\r\nCache-Control: no-cache\r\n"
        if headers["Content-Length"] == nil { head += "Content-Length: \(body.count)\r\n" }
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var packet = Data(head.utf8)
        packet.append(body)
        conn.send(content: packet, completion: .contentProcessed { _ in conn.cancel() })
    }

    static func contentType(_ ext: String) -> String {
        switch ext.lowercased() {
        case "m3u8": return "application/vnd.apple.mpegurl"
        case "ts": return "video/mp2t"
        case "aac": return "audio/aac"
        case "mp3": return "audio/mpeg"
        case "ac3": return "audio/ac3"
        case "ec3": return "audio/eac3"
        case "m4a", "cmfa": return "audio/mp4"
        case "vtt", "webvtt": return "text/vtt"
        default: return "video/mp4"
        }
    }
}
