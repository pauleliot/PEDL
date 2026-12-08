import Foundation
import WebKit

/// Cookies du navigateur intégré (WKWebsiteDataStore) applicables à une URL.
enum WebCookies {
    @MainActor
    static func cookies(for url: URL) async -> [HTTPCookie] {
        let all: [HTTPCookie] = await withCheckedContinuation { cont in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cont.resume(returning: $0) }
        }
        guard let host = url.host?.lowercased() else { return [] }
        let path = url.path.isEmpty ? "/" : url.path
        let secure = url.scheme?.lowercased() == "https"
        return all.filter { c in
            var domain = c.domain.lowercased()
            if domain.hasPrefix(".") { domain.removeFirst() }
            let domainOK = host == domain || host.hasSuffix("." + domain)
            let pathOK = path.hasPrefix(c.path)
            let secureOK = !c.isSecure || secure
            let notExpired = c.expiresDate.map { $0 > Date() } ?? true
            return domainOK && pathOK && secureOK && notExpired
        }
    }

    @MainActor
    static func headers(for url: URL, base: [String: String]) async -> [String: String] {
        var h = base
        let cookies = await cookies(for: url)
        HTTPCookie.requestHeaderFields(with: cookies).forEach { h[$0.key] = $0.value }
        return h
    }
}

/// Télécharge et analyse un manifeste pour proposer qualités / pistes audio.
enum StreamAnalyzer {
    static func fetch(_ url: URL, headers: [String: String]) async throws -> (Data, URL) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
        return (data, resp.url ?? url)
    }

    @MainActor
    static func analyze(_ stream: DetectedStream) async -> StreamInfo {
        let base = DownloadRequest.baseHeaders(page: stream.pageURL, userAgent: stream.userAgent)
        let headers = await WebCookies.headers(for: stream.url, base: base)
        do {
            switch stream.kind {
            case .hls: return try await analyzeHLS(stream.url, headers: headers)
            case .dash: return try await analyzeDASH(stream.url, headers: headers)
            case .progressive: return await analyzeProgressive(stream.url, headers: headers)
            }
        } catch {
            var info = StreamInfo(kind: stream.kind)
            info.unsupportedReason = "Analyse impossible : \(error.localizedDescription)"
            return info
        }
    }

    static func analyzeHLS(_ url: URL, headers: [String: String]) async throws -> StreamInfo {
        let (data, finalURL) = try await fetch(url, headers: headers)
        let text = String(decoding: data, as: UTF8.self)
        var info = StreamInfo(kind: .hls)
        switch try HLSParser.parse(text, baseURL: finalURL) {
        case .master(let master):
            info.isDRM = master.isDRM
            info.videos = master.variants.enumerated().map { i, v in
                VideoOption(id: "v\(i)", label: Format.qualityLabel(height: v.height, bandwidth: v.averageBandwidth ?? v.bandwidth, codecs: v.codecs),
                            height: v.height, bandwidth: v.bandwidth, codecs: v.codecs, url: v.url, audioGroup: v.audioGroup)
            }
            var seen = Set<String>()
            for a in master.audios {
                let key = "\(a.language ?? "")|\(a.name)"
                guard seen.insert(key).inserted else { continue }
                var label = a.name
                if let lang = Format.languageName(a.language), !label.localizedCaseInsensitiveContains(lang) { label += " (\(lang))" }
                if let ch = a.channels, ch.hasPrefix("6") || ch.hasPrefix("8") { label += " · 5.1" }
                info.audios.append(AudioOption(id: "a\(info.audios.count)", label: label, name: a.name, language: a.language,
                                               isDefault: a.isDefault, hlsURL: a.url))
            }
            info.subtitles = master.subtitles.enumerated().map { i, s in
                SubtitleOption(id: "s\(i)", label: s.name, language: s.language, url: s.url)
            }
            // La plus petite variante donne durée / DRM / live.
            if let smallest = master.variants.min(by: { $0.bandwidth < $1.bandwidth }),
               let fetched = try? await fetch(smallest.url, headers: headers),
               let parsed = try? HLSParser.parse(String(decoding: fetched.0, as: UTF8.self), baseURL: fetched.1),
               case .media(let media) = parsed {
                info.duration = media.duration
                info.isDRM = info.isDRM || media.isDRM
                info.isLive = media.isLive
            }
        case .media(let media):
            info.duration = media.duration
            info.isDRM = media.isDRM
            info.isLive = media.isLive
            info.videos = [VideoOption(id: "v0", label: "Source", height: nil, bandwidth: 0, codecs: nil, url: finalURL)]
        }
        for i in info.videos.indices where info.duration > 0 && info.videos[i].bandwidth > 0 {
            info.videos[i].estimatedBytes = Int64(Double(info.videos[i].bandwidth) * info.duration / 8)
        }
        return info
    }

    static func analyzeDASH(_ url: URL, headers: [String: String]) async throws -> StreamInfo {
        let (data, finalURL) = try await fetch(url, headers: headers)
        let mpd = try DASHParser.parse(data: data, url: finalURL)
        var info = StreamInfo(kind: .dash, duration: mpd.duration, isDRM: mpd.isDRM, isLive: mpd.isLive)
        // AVFoundation ne lit pas le WebM : on ne garde que le MP4/fMP4.
        let videos = mpd.videos.filter { !$0.isDRM && !$0.isWebM }
        let audios = DASHParser.distinctAudios(mpd.audios.filter { !$0.isDRM && !$0.isWebM })
        if videos.isEmpty && !mpd.videos.isEmpty && !mpd.isDRM {
            info.unsupportedReason = "Pistes vidéo WebM/VP9 uniquement : non lisibles sur iOS."
        }
        let bestAudio = audios.map(\.bandwidth).max() ?? 0
        info.videos = videos.enumerated().map { i, v in
            VideoOption(id: "v\(i)", label: Format.qualityLabel(height: v.height, bandwidth: v.bandwidth, codecs: v.codecs),
                        height: v.height, bandwidth: v.bandwidth, codecs: v.codecs, url: nil, audioGroup: nil, dashTrack: v,
                        estimatedBytes: mpd.duration > 0 ? Int64(Double(v.bandwidth + bestAudio) * mpd.duration / 8) : nil)
        }
        info.audios = audios.enumerated().map { i, a in
            var label = a.label ?? Format.languageName(a.language) ?? "Piste \(i + 1)"
            if let lang = Format.languageName(a.language), !label.localizedCaseInsensitiveContains(lang) { label += " (\(lang))" }
            if let ch = a.channels, ch.hasPrefix("6") || ch.hasPrefix("8") || ch == "F801" { label += " · 5.1" }
            return AudioOption(id: "a\(i)", label: label, name: a.label ?? a.language ?? "audio", language: a.language,
                               isDefault: i == 0, hlsURL: nil, dashTrack: a)
        }
        return info
    }

    static func analyzeProgressive(_ url: URL, headers: [String: String]) async -> StreamInfo {
        var size: Int64?
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        if let result = try? await URLSession.shared.data(for: req), result.1.expectedContentLength > 0 {
            size = result.1.expectedContentLength
        }
        let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension.lowercased()
        var info = StreamInfo(kind: .progressive)
        info.videos = [VideoOption(id: "v0", label: "Fichier \(ext.uppercased())", height: nil, bandwidth: 0, codecs: nil,
                                   url: url, estimatedBytes: size)]
        if ext == "webm" || ext == "mkv" {
            info.unsupportedReason = nil // téléchargeable, mais lecture intégrée impossible : signalé dans l'UI
        }
        return info
    }
}

extension DownloadRequest {
    static func baseHeaders(page: URL?, userAgent: String?) -> [String: String] {
        var h: [String: String] = [:]
        if let page {
            h["Referer"] = page.absoluteString
            if let scheme = page.scheme, let host = page.host { h["Origin"] = "\(scheme)://\(host)" }
        }
        if let userAgent { h["User-Agent"] = userAgent }
        return h
    }
}
