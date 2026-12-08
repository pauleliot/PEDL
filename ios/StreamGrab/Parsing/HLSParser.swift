import Foundation

struct HLSVariant: Hashable {
    var url: URL
    var bandwidth: Int
    var averageBandwidth: Int?
    var width: Int?
    var height: Int?
    var codecs: String?
    var frameRate: Double?
    var audioGroup: String?
    var subtitlesGroup: String?
}

struct HLSRendition: Hashable {
    var type: String          // AUDIO, SUBTITLES, CLOSED-CAPTIONS, VIDEO
    var groupId: String?
    var name: String
    var language: String?
    var isDefault: Bool
    var url: URL?
    var channels: String?
}

struct HLSMaster {
    var variants: [HLSVariant]
    var renditions: [HLSRendition]
    var isDRM: Bool

    var audios: [HLSRendition] { renditions.filter { $0.type == "AUDIO" } }
    var subtitles: [HLSRendition] { renditions.filter { $0.type == "SUBTITLES" } }
}

struct HLSSegment: Hashable {
    var url: URL
    var duration: Double
    var sequence: Int
    var byteRange: ByteRange?
    var keyMethod: String?
    var keyURL: URL?
    var keyIV: String?
    var mapURL: URL? = nil          // EXT-X-MAP (segment d'initialisation fMP4)
    var mapRange: ByteRange? = nil
    var discontinuity = false       // EXT-X-DISCONTINUITY avant ce segment
}

struct HLSMedia {
    var segments: [HLSSegment]
    var duration: Double
    var isDRM: Bool
    var isLive: Bool
}

enum HLSPlaylist {
    case master(HLSMaster)
    case media(HLSMedia)
}

enum HLSParserError: LocalizedError {
    case notAPlaylist
    var errorDescription: String? { "Ce n'est pas une playlist HLS valide." }
}

enum HLSParser {
    /// Parse "KEY=VALUE,KEY=\"valeur, avec virgule\"".
    static func attributes(_ s: Substring) -> [String: String] {
        var result: [String: String] = [:]
        var i = s.startIndex
        while i < s.endIndex {
            guard let eq = s[i...].firstIndex(of: "=") else { break }
            let key = s[i..<eq].trimmingCharacters(in: .whitespaces)
            var j = s.index(after: eq)
            var value = ""
            if j < s.endIndex, s[j] == "\"" {
                let start = s.index(after: j)
                let end = s[start...].firstIndex(of: "\"") ?? s.endIndex
                value = String(s[start..<end])
                j = end < s.endIndex ? s.index(after: end) : end
                if j < s.endIndex, s[j] == "," { j = s.index(after: j) }
            } else {
                let end = s[j...].firstIndex(of: ",") ?? s.endIndex
                value = String(s[j..<end])
                j = end < s.endIndex ? s.index(after: end) : end
            }
            result[key] = value
            i = j
        }
        return result
    }

    static func isDRMKey(_ a: [String: String]) -> Bool {
        let method = (a["METHOD"] ?? "").uppercased()
        if method.isEmpty || method == "NONE" { return false }
        if method.hasPrefix("SAMPLE-AES") { return true }
        let fmt = (a["KEYFORMAT"] ?? "").lowercased()
        let drmFormats = ["com.apple.streamingkeydelivery", "com.widevine", "edef8ba9", "com.microsoft.playready", "9a04f079", "com.microsoft"]
        if drmFormats.contains(where: { fmt.contains($0) }) { return true }
        if (a["URI"] ?? "").lowercased().hasPrefix("skd:") { return true }
        return false
    }

    static func parse(_ text: String, baseURL: URL) throws -> HLSPlaylist {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else { throw HLSParserError.notAPlaylist }
        return text.contains("#EXT-X-STREAM-INF") ? .master(parseMaster(text, baseURL: baseURL)) : .media(parseMedia(text, baseURL: baseURL))
    }

    private static func lines(_ text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { Substring($0.trimmingCharacters(in: .whitespaces)) }
            .filter { !$0.isEmpty }
    }

    private static func resolve(_ s: String, _ base: URL) -> URL? {
        URL(string: s, relativeTo: base)?.absoluteURL
    }

    static func parseMaster(_ text: String, baseURL: URL) -> HLSMaster {
        let ls = lines(text)
        var variants: [HLSVariant] = []
        var renditions: [HLSRendition] = []
        var drm = false
        var i = 0
        while i < ls.count {
            let line = ls[i]
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let a = attributes(line.dropFirst("#EXT-X-STREAM-INF:".count))
                var j = i + 1
                while j < ls.count, ls[j].hasPrefix("#") { j += 1 }
                if j < ls.count, let url = resolve(String(ls[j]), baseURL) {
                    let res = (a["RESOLUTION"] ?? "").split(separator: "x").compactMap { Int($0) }
                    variants.append(HLSVariant(
                        url: url,
                        bandwidth: Int(a["BANDWIDTH"] ?? "") ?? 0,
                        averageBandwidth: Int(a["AVERAGE-BANDWIDTH"] ?? ""),
                        width: res.count == 2 ? res[0] : nil,
                        height: res.count == 2 ? res[1] : nil,
                        codecs: a["CODECS"],
                        frameRate: Double(a["FRAME-RATE"] ?? ""),
                        audioGroup: a["AUDIO"],
                        subtitlesGroup: a["SUBTITLES"]))
                }
                i = j + 1
                continue
            } else if line.hasPrefix("#EXT-X-MEDIA:") {
                let a = attributes(line.dropFirst("#EXT-X-MEDIA:".count))
                renditions.append(HLSRendition(
                    type: (a["TYPE"] ?? "").uppercased(),
                    groupId: a["GROUP-ID"],
                    name: a["NAME"] ?? a["LANGUAGE"] ?? "Piste",
                    language: a["LANGUAGE"],
                    isDefault: a["DEFAULT"] == "YES",
                    url: a["URI"].flatMap { resolve($0, baseURL) },
                    channels: a["CHANNELS"]))
            } else if line.hasPrefix("#EXT-X-SESSION-KEY:") {
                if isDRMKey(attributes(line.dropFirst("#EXT-X-SESSION-KEY:".count))) { drm = true }
            }
            i += 1
        }
        variants.sort { a, b in
            let va = a.height != nil, vb = b.height != nil
            if va != vb { return va }
            if (a.height ?? 0) != (b.height ?? 0) { return (a.height ?? 0) > (b.height ?? 0) }
            return a.bandwidth > b.bandwidth
        }
        return HLSMaster(variants: variants, renditions: renditions, isDRM: drm)
    }

    static func parseMedia(_ text: String, baseURL: URL) -> HLSMedia {
        var segments: [HLSSegment] = []
        var duration = 0.0
        var segDuration = 0.0
        var sequence = 0
        var drm = false
        var endList = false
        var vod = false
        var keyMethod: String?
        var keyURL: URL?
        var keyIV: String?
        var range: ByteRange?
        var lastEnd: Int64 = 0
        var mapURL: URL?
        var mapRange: ByteRange?
        var discontinuity = false
        for line in lines(text) {
            if line.hasPrefix("#") {
                if line.hasPrefix("#EXT-X-MAP:") {
                    let a = attributes(line.dropFirst(11))
                    mapURL = a["URI"].flatMap { resolve($0, baseURL) }
                    if let br = a["BYTERANGE"] {
                        let parts = br.split(separator: "@")
                        mapRange = ByteRange(offset: parts.count > 1 ? (Int64(parts[1]) ?? 0) : 0, length: Int64(parts.first ?? "") ?? 0)
                    } else {
                        mapRange = nil
                    }
                } else if line.hasPrefix("#EXT-X-DISCONTINUITY") && !line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
                    discontinuity = true
                } else if line.hasPrefix("#EXTINF:") {
                    let v = line.dropFirst(8).split(separator: ",").first.map(String.init) ?? "0"
                    segDuration = Double(v) ?? 0
                } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                    sequence = Int(line.dropFirst(22)) ?? 0
                } else if line.hasPrefix("#EXT-X-KEY:") {
                    let a = attributes(line.dropFirst(11))
                    if isDRMKey(a) { drm = true }
                    let m = (a["METHOD"] ?? "NONE").uppercased()
                    keyMethod = m == "NONE" ? nil : m
                    keyURL = a["URI"].flatMap { resolve($0, baseURL) }
                    keyIV = a["IV"]
                } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                    let parts = line.dropFirst(17).split(separator: "@")
                    let len = Int64(parts.first ?? "") ?? 0
                    let off = parts.count > 1 ? (Int64(parts[1]) ?? 0) : lastEnd
                    range = ByteRange(offset: off, length: len)
                } else if line.hasPrefix("#EXT-X-ENDLIST") {
                    endList = true
                } else if line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") {
                    vod = line.dropFirst(21).trimmingCharacters(in: .whitespaces) == "VOD"
                }
                continue
            }
            guard let url = resolve(String(line), baseURL) else { continue }
            segments.append(HLSSegment(url: url, duration: segDuration, sequence: sequence + segments.count,
                                       byteRange: range, keyMethod: keyMethod, keyURL: keyURL, keyIV: keyIV,
                                       mapURL: mapURL, mapRange: mapRange, discontinuity: discontinuity))
            if let r = range { lastEnd = r.offset + r.length }
            duration += segDuration
            segDuration = 0
            range = nil
            discontinuity = false
        }
        return HLSMedia(segments: segments, duration: duration, isDRM: drm, isLive: !endList && !vod)
    }
}
