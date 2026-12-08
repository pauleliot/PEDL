import Foundation

/// DASH : téléchargement segment par segment de la vidéo choisie et de chaque piste audio
/// (un fichier fMP4 par piste, avec point de reprise), puis remultiplexage en un seul MP4.
final class DASHDownloader {
    struct Checkpoint: Codable {
        var initWritten = false
        var segmentsDone = 0
        var bytes: UInt64 = 0
    }

    enum DASHError: LocalizedError {
        case http(Int, URL)
        var errorDescription: String? {
            switch self { case .http(let code, let url): return "HTTP \(code) sur \(url.lastPathComponent)" }
        }
    }

    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 8
        c.timeoutIntervalForRequest = 30
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    static func workDir(for id: UUID) -> URL {
        let dir = FilePaths.work.appendingPathComponent(id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func cleanup(id: UUID) {
        try? FileManager.default.removeItem(at: FilePaths.work.appendingPathComponent(id.uuidString, isDirectory: true))
    }

    /// Lance (ou reprend) le téléchargement. Annulable via la Task englobante.
    /// - Returns: URL du MP4 final dans Documents/StreamGrab.
    func run(id: UUID, request: DownloadRequest, headers: [String: String],
             progress: @escaping @Sendable (Double, Int64) -> Void,
             phase: @escaping @Sendable (DownloadState) -> Void) async throws -> URL {
        guard let video = request.video.dashTrack else { throw DASHParserError.invalid("piste vidéo absente") }
        let audios = request.audios.compactMap(\.dashTrack)
        let tracks = [video] + audios
        let dir = Self.workDir(for: id)
        let parallel = max(1, min(12, Prefs.defaults.integer(forKey: Prefs.dashParallelSegments)))
        let total = tracks.reduce(0) { $0 + $1.segments.count + ($1.initSegment == nil ? 0 : 1) }
        var done = 0
        var bytesTotal: Int64 = 0
        var files: [URL] = []

        for (index, track) in tracks.enumerated() {
            let file = dir.appendingPathComponent("track\(index).mp4")
            let cpURL = dir.appendingPathComponent("track\(index).json")
            var cp = (try? JSONDecoder().decode(Checkpoint.self, from: Data(contentsOf: cpURL))) ?? Checkpoint()
            if !FileManager.default.fileExists(atPath: file.path) { cp = Checkpoint() }
            if cp.bytes == 0 {
                FileManager.default.createFile(atPath: file.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.truncate(atOffset: cp.bytes)
            try handle.seekToEnd()

            func save() throws { try JSONEncoder().encode(cp).write(to: cpURL, options: .atomic) }

            done += cp.segmentsDone + (cp.initWritten ? 1 : 0)
            bytesTotal += Int64(cp.bytes)

            if let initRef = track.initSegment, !cp.initWritten {
                let data = try await fetch(initRef, headers: headers)
                try handle.write(contentsOf: data)
                cp.initWritten = true
                cp.bytes += UInt64(data.count)
                try save()
                done += 1
                bytesTotal += Int64(data.count)
                progress(Double(done) / Double(max(total, 1)) * 0.95, bytesTotal)
            }

            var next = cp.segmentsDone
            while next < track.segments.count {
                try Task.checkCancellation()
                let batch = Array(track.segments[next..<min(next + parallel, track.segments.count)])
                let datas = try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                    for (i, seg) in batch.enumerated() {
                        group.addTask { (i, try await self.fetch(seg, headers: headers)) }
                    }
                    var results = [Data?](repeating: nil, count: batch.count)
                    for try await (i, d) in group { results[i] = d }
                    return results.compactMap { $0 }
                }
                for d in datas {
                    try handle.write(contentsOf: d)
                    cp.bytes += UInt64(d.count)
                    bytesTotal += Int64(d.count)
                }
                next += batch.count
                cp.segmentsDone = next
                try save()
                done += batch.count
                progress(Double(done) / Double(max(total, 1)) * 0.95, bytesTotal)
            }
            files.append(file)
        }

        phase(.processing)
        let output = FilePaths.downloads.appendingPathComponent("\(id.uuidString).mp4")
        var inputs = [Remuxer.Input(url: files[0], isVideo: true, language: nil, title: nil)]
        for (i, a) in audios.enumerated() {
            inputs.append(Remuxer.Input(url: files[i + 1], isVideo: false, language: a.language, title: a.label))
        }
        try await Remuxer.remux(inputs, to: output)
        Self.cleanup(id: id)
        progress(1, bytesTotal)
        return output
    }

    private func fetch(_ ref: SegmentRef, headers: [String: String], attempt: Int = 0) async throws -> Data {
        var req = URLRequest(url: ref.url)
        headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        if let r = ref.range { req.setValue(r.httpHeader, forHTTPHeaderField: "Range") }
        req.allowsCellularAccess = Prefs.allowsCellular
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw DASHError.http(http.statusCode, ref.url)
            }
            return data
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if attempt >= 4 { throw error }
            try await Task.sleep(nanoseconds: UInt64(500_000_000 * (attempt + 1) * (attempt + 1)))
            return try await fetch(ref, headers: headers, attempt: attempt + 1)
        }
    }
}
