import Foundation

struct ByteRange: Codable, Hashable {
    var offset: Int64
    var length: Int64
    var httpHeader: String { "bytes=\(offset)-\(offset + length - 1)" }
}

/// Référence à un segment (ou fichier) téléchargeable.
struct SegmentRef: Codable, Hashable {
    var url: URL
    var range: ByteRange?
    var duration: Double
}

/// Piste DASH (Representation) avec ses segments.
struct DASHTrack: Codable, Hashable {
    enum Kind: String, Codable { case video, audio, text }
    var id: String
    var kind: Kind
    var bandwidth: Int
    var width: Int?
    var height: Int?
    var codecs: String?
    var mimeType: String?
    var language: String?
    var label: String?
    var channels: String?
    var isDRM: Bool
    var initSegment: SegmentRef?
    var segments: [SegmentRef]

    var isWebM: Bool { (mimeType ?? "").contains("webm") }
}

struct VideoOption: Identifiable, Hashable, Codable {
    var id: String
    var label: String
    var height: Int?
    var bandwidth: Int           // HLS : BANDWIDTH (pic) déclaré — sert à choisir la variante
    var codecs: String?
    var url: URL?                // HLS : playlist de la variante ; progressif : fichier
    var audioGroup: String?
    var dashTrack: DASHTrack?
    var estimatedBytes: Int64?
}

struct AudioOption: Identifiable, Hashable, Codable {
    var id: String
    var label: String
    var name: String
    var language: String?
    var isDefault: Bool
    var hlsURL: URL?
    var dashTrack: DASHTrack?
}

struct SubtitleOption: Identifiable, Hashable, Codable {
    var id: String
    var label: String
    var language: String?
    var url: URL? = nil          // HLS : playlist WebVTT
}

/// Résultat de l'analyse d'un flux.
struct StreamInfo {
    var kind: StreamKind
    var duration: Double = 0
    var isDRM = false
    var isLive = false
    var videos: [VideoOption] = []
    var audios: [AudioOption] = []
    var subtitles: [SubtitleOption] = []
    var unsupportedReason: String?

    var isDownloadable: Bool { !isDRM && !isLive && unsupportedReason == nil && !videos.isEmpty }
}

/// Tout ce qu'il faut pour (re)lancer un téléchargement — stocké encodé dans DownloadItem.
struct DownloadRequest: Codable {
    var title: String
    var kind: StreamKind
    var streamURL: URL
    var pageURL: URL?
    var posterURL: URL?
    var userAgent: String?
    var duration: Double
    var video: VideoOption
    var audios: [AudioOption]
    var subtitles: [SubtitleOption]

    var headers: [String: String] { DownloadRequest.baseHeaders(page: pageURL, userAgent: userAgent) }
}

enum Format {
    static func bytes(_ b: Int64?) -> String {
        guard let b, b > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }

    static func bitrate(_ bps: Int) -> String {
        guard bps > 0 else { return "" }
        return bps >= 1_000_000 ? String(format: "%.1f Mb/s", Double(bps) / 1e6) : "\(bps / 1000) kb/s"
    }

    static func duration(_ s: Double) -> String {
        guard s.isFinite, s > 0 else { return "" }
        let t = Int(s.rounded())
        let h = t / 3600, m = (t % 3600) / 60, sec = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    static func qualityLabel(height: Int?, bandwidth: Int, codecs: String?) -> String {
        var parts: [String] = []
        if let height, height > 0 { parts.append("\(height)p") }
        else if let codecs, !codecs.contains("avc"), !codecs.contains("hvc"), !codecs.contains("hev"), !codecs.contains("av01"), !codecs.contains("vp") {
            parts.append("Audio seul")
        } else { parts.append("Qualité") }
        let r = bitrate(bandwidth)
        if !r.isEmpty { parts.append(r) }
        return parts.joined(separator: " · ")
    }

    static func languageName(_ code: String?) -> String? {
        guard let code, !code.isEmpty else { return nil }
        return Locale.current.localizedString(forLanguageCode: code)?.capitalized
    }
}
