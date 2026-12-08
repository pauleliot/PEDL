import Foundation

enum StreamKind: String, Codable, Hashable {
    case hls, dash, progressive

    var label: String {
        switch self {
        case .hls: return "HLS"
        case .dash: return "DASH"
        case .progressive: return "MP4"
        }
    }
}

/// Flux repéré dans une page par le détecteur JavaScript.
struct DetectedStream: Identifiable, Hashable {
    let id: String          // URL normalisée
    let url: URL
    let kind: StreamKind
    var pageURL: URL?
    var title: String
    var posterURL: URL?
    var userAgent: String?
    let detectedAt: Date

    init?(message body: Any, fallbackTitle: String?, fallbackPage: URL?) {
        guard let dict = body as? [String: Any],
              let urlString = dict["url"] as? String,
              let url = URL(string: urlString),
              let kindRaw = dict["kind"] as? String,
              let kind = StreamKind(rawValue: kindRaw) else { return nil }
        self.url = url
        self.kind = kind
        self.id = DetectedStream.normalize(url)
        self.pageURL = (dict["pageUrl"] as? String).flatMap(URL.init(string:)) ?? fallbackPage
        let t = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.title = t.isEmpty ? (fallbackTitle ?? url.lastPathComponent) : t
        self.posterURL = (dict["poster"] as? String).flatMap(URL.init(string:))
        self.userAgent = dict["userAgent"] as? String
        self.detectedAt = Date()
    }

    static func normalize(_ url: URL) -> String {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        c.fragment = nil
        c.queryItems = c.queryItems?.sorted { $0.name < $1.name }
        return c.string ?? url.absoluteString
    }

    var host: String { url.host ?? "" }
}
