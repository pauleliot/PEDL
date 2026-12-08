import Foundation
import CommonCrypto

/// HLS "maison" : télécharge les segments de la variante choisie, des pistes audio et des
/// sous-titres (déchiffrement AES-128 inclus) et réécrit des playlists locales.
/// Le dossier obtenu est relu hors ligne par AVPlayer via `LocalHLSServer`, avec le choix
/// natif de la langue audio et des sous-titres.
///
/// On n'utilise pas AVAssetDownloadURLSession : ce sont des démons système qui y écrivent
/// dans le conteneur de l'app, ce qui échoue ("vous n'avez pas l'autorisation…") avec
/// les apps re-signées par les services de sideload.
final class HLSSegmentDownloader {
    enum HLSError: LocalizedError {
        case notMedia(String)
        case drm
        case http(Int, URL)
        case decrypt
        var errorDescription: String? {
            switch self {
            case .notMedia(let s): return "Playlist inattendue (\(s))."
            case .drm: return "Contenu protégé par DRM."
            case .http(let code, let url): return "HTTP \(code) sur \(url.lastPathComponent)"
            case .decrypt: return "Déchiffrement AES-128 impossible."
            }
        }
    }

    /// Clés AES partagées entre les téléchargements parallèles.
    private actor KeyStore {
        private var keys: [URL: Task<Data, Error>] = [:]
        func key(_ url: URL, fetch: @escaping @Sendable () async throws -> Data) async throws -> Data {
            if let t = keys[url] { return try await t.value }
            let t = Task { try await fetch() }
            keys[url] = t
            return try await t.value
        }
    }

    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 8
        c.timeoutIntervalForRequest = 30
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    /// Racine servie par LocalHLSServer.
    static var offlineRoot: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Offline", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func directory(for id: UUID) -> URL {
        offlineRoot.appendingPathComponent("\(id.uuidString).sgoffline", isDirectory: true)
    }

    static func cleanup(id: UUID) {
        try? FileManager.default.removeItem(at: directory(for: id))
    }

    private struct Track {
        let folder: String
        let media: HLSMedia
    }

    func run(id: UUID, request: DownloadRequest, headers: [String: String],
             progress: @escaping @Sendable (Double, Int64) -> Void) async throws -> URL {
        guard let videoURL = request.video.url else { throw HLSError.notMedia("variante absente") }
        let dir = Self.directory(for: id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Lecture des playlists media
        var tracks: [Track] = [Track(folder: "video", media: try await media(videoURL, headers: headers))]
        let separateAudios = request.audios.filter { $0.hlsURL != nil }
        for (i, a) in separateAudios.enumerated() {
            tracks.append(Track(folder: "audio\(i)", media: try await media(a.hlsURL!, headers: headers)))
        }
        let subtitles = request.subtitles.filter { $0.url != nil }
        for (i, s) in subtitles.enumerated() {
            tracks.append(Track(folder: "subs\(i)", media: try await media(s.url!, headers: headers)))
        }
        if tracks.contains(where: { $0.media.isDRM }) { throw HLSError.drm }

        let total = tracks.reduce(0) { $0 + $1.media.segments.count }
        var done = 0
        var bytes: Int64 = 0
        let parallel = max(1, min(12, Prefs.defaults.integer(forKey: Prefs.dashParallelSegments)))
        let keys = KeyStore()

        // 2. Segments (un fichier par segment : la reprise saute ceux déjà présents)
        for track in tracks {
            let folder = dir.appendingPathComponent(track.folder, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let segments = track.media.segments

            // Segments d'initialisation (EXT-X-MAP), dans l'ordre d'apparition
            var mapNames: [String: String] = [:]
            for seg in segments {
                guard let mapURL = seg.mapURL else { continue }
                let key = mapKey(mapURL, seg.mapRange)
                if mapNames[key] != nil { continue }
                let name = "init\(mapNames.count).mp4"
                mapNames[key] = name
                let file = folder.appendingPathComponent(name)
                if !FileManager.default.fileExists(atPath: file.path) {
                    let data = try await fetch(SegmentRef(url: mapURL, range: seg.mapRange, duration: 0), headers: headers)
                    try data.write(to: file, options: .atomic)
                }
            }

            var index = 0
            while index < segments.count {
                try Task.checkCancellation()
                let batch = Array(index..<min(index + parallel, segments.count))
                let written = try await withThrowingTaskGroup(of: Int64.self) { group in
                    for i in batch {
                        let seg = segments[i]
                        let file = folder.appendingPathComponent(segmentName(i, seg))
                        if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 {
                            group.addTask { Int64(size) }
                            continue
                        }
                        group.addTask {
                            var data = try await self.fetch(SegmentRef(url: seg.url, range: seg.byteRange, duration: seg.duration), headers: headers)
                            if seg.keyMethod == "AES-128", let keyURL = seg.keyURL {
                                let key = try await keys.key(keyURL) {
                                    try await self.fetch(SegmentRef(url: keyURL, range: nil, duration: 0), headers: headers)
                                }
                                data = try Self.decrypt(data, key: key, iv: Self.iv(for: seg))
                            }
                            try data.write(to: file, options: .atomic)
                            return Int64(data.count)
                        }
                    }
                    var sum: Int64 = 0
                    for try await n in group { sum += n }
                    return sum
                }
                index += batch.count
                done += batch.count
                bytes += written
                progress(Double(done) / Double(max(total, 1)), bytes)
            }

            // 3. Playlist media locale
            try localMediaPlaylist(segments, mapNames: mapNames)
                .write(to: folder.appendingPathComponent("index.m3u8"), atomically: true, encoding: .utf8)
        }

        // 4. Master locale : choix de langue / sous-titres dans le lecteur
        try masterPlaylist(request: request, separateAudios: separateAudios, subtitles: subtitles)
            .write(to: dir.appendingPathComponent("master.m3u8"), atomically: true, encoding: .utf8)
        progress(1, bytes)
        return dir
    }

    // MARK: playlists

    private func mapKey(_ url: URL, _ range: ByteRange?) -> String {
        url.absoluteString + (range.map { "@\($0.offset)-\($0.length)" } ?? "")
    }

    private func segmentName(_ index: Int, _ seg: HLSSegment) -> String {
        let ext = seg.url.pathExtension.lowercased()
        let known = ["ts", "aac", "mp4", "m4s", "m4a", "m4v", "vtt", "webvtt", "mp3", "ac3", "ec3", "cmfv", "cmfa"]
        return String(format: "s%05d.", index) + (known.contains(ext) ? ext : "ts")
    }

    private func localMediaPlaylist(_ segments: [HLSSegment], mapNames: [String: String]) -> String {
        let target = Int((segments.map(\.duration).max() ?? 6).rounded(.up))
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:\(max(target, 1))",
                     "#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-PLAYLIST-TYPE:VOD"]
        var currentMap: String?
        for (i, seg) in segments.enumerated() {
            if seg.discontinuity && i > 0 { lines.append("#EXT-X-DISCONTINUITY") }
            if let mapURL = seg.mapURL, let name = mapNames[mapKey(mapURL, seg.mapRange)], name != currentMap {
                lines.append("#EXT-X-MAP:URI=\"\(name)\"")
                currentMap = name
            }
            lines.append(String(format: "#EXTINF:%.6f,", seg.duration))
            lines.append(segmentName(i, seg))
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    private func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "'") + "\"" }

    private func masterPlaylist(request: DownloadRequest, separateAudios: [AudioOption], subtitles: [SubtitleOption]) -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7"]
        let hasAudioGroup = !request.audios.isEmpty
        var separateIndex = 0
        for (i, a) in request.audios.enumerated() {
            var attrs = ["TYPE=AUDIO", "GROUP-ID=\"aud\"", "NAME=\(quoted(a.name))",
                         "DEFAULT=\(i == 0 ? "YES" : "NO")", "AUTOSELECT=YES"]
            if let lang = a.language { attrs.append("LANGUAGE=\(quoted(lang))") }
            if a.hlsURL != nil {
                attrs.append("URI=\"audio\(separateIndex)/index.m3u8\"")
                separateIndex += 1
            }
            lines.append("#EXT-X-MEDIA:" + attrs.joined(separator: ","))
        }
        for (i, s) in subtitles.enumerated() {
            var attrs = ["TYPE=SUBTITLES", "GROUP-ID=\"subs\"", "NAME=\(quoted(s.label))", "DEFAULT=NO", "AUTOSELECT=YES"]
            if let lang = s.language { attrs.append("LANGUAGE=\(quoted(lang))") }
            attrs.append("URI=\"subs\(i)/index.m3u8\"")
            lines.append("#EXT-X-MEDIA:" + attrs.joined(separator: ","))
        }
        var inf = ["BANDWIDTH=\(request.video.bandwidth > 0 ? request.video.bandwidth : 2_000_000)"]
        if let codecs = request.video.codecs { inf.append("CODECS=\(quoted(codecs))") }
        if hasAudioGroup { inf.append("AUDIO=\"aud\"") }
        if !subtitles.isEmpty { inf.append("SUBTITLES=\"subs\"") }
        lines.append("#EXT-X-STREAM-INF:" + inf.joined(separator: ","))
        lines.append("video/index.m3u8")
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: réseau

    private func media(_ url: URL, headers: [String: String]) async throws -> HLSMedia {
        let data = try await fetch(SegmentRef(url: url, range: nil, duration: 0), headers: headers)
        switch try HLSParser.parse(String(decoding: data, as: UTF8.self), baseURL: url) {
        case .media(let m):
            if m.isLive { throw HLSError.notMedia("flux en direct") }
            return m
        case .master(let master):
            // Certaines pistes renvoient un master : on prend sa meilleure variante.
            guard let best = master.variants.first else { throw HLSError.notMedia("master vide") }
            return try await media(best.url, headers: headers)
        }
    }

    private func fetch(_ ref: SegmentRef, headers: [String: String], attempt: Int = 0) async throws -> Data {
        var req = URLRequest(url: ref.url)
        headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        if let r = ref.range { req.setValue(r.httpHeader, forHTTPHeaderField: "Range") }
        req.allowsCellularAccess = Prefs.allowsCellular
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw HLSError.http(http.statusCode, ref.url)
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

    // MARK: AES-128

    static func iv(for seg: HLSSegment) -> Data {
        if let hex = seg.keyIV?.lowercased().replacingOccurrences(of: "0x", with: ""), !hex.isEmpty {
            let padded = String(repeating: "0", count: max(0, 32 - hex.count)) + hex
            var bytes = [UInt8]()
            var i = padded.startIndex
            while i < padded.endIndex, bytes.count < 16 {
                let j = padded.index(i, offsetBy: 2)
                bytes.append(UInt8(padded[i..<j], radix: 16) ?? 0)
                i = j
            }
            return Data(bytes)
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        var n = UInt64(max(0, seg.sequence))
        for k in stride(from: 15, through: 8, by: -1) {
            bytes[k] = UInt8(n & 0xff)
            n >>= 8
        }
        return Data(bytes)
    }

    static func decrypt(_ data: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128 else { throw HLSError.decrypt }
        let capacity = data.count + kCCBlockSizeAES128
        var out = Data(count: capacity)
        var outLength = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyPtr.baseAddress, kCCKeySizeAES128, ivPtr.baseAddress,
                                inPtr.baseAddress, data.count, outPtr.baseAddress, capacity, &outLength)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw HLSError.decrypt }
        out.count = outLength
        return out
    }
}
