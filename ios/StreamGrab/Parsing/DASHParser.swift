import Foundation

/// Mini arbre XML (suffisant pour un MPD).
final class XMLElementNode {
    let name: String
    let attributes: [String: String]
    var children: [XMLElementNode] = []
    var text = ""
    weak var parent: XMLElementNode?

    init(name: String, attributes: [String: String]) {
        // On ignore les préfixes de namespace (mpd:Period -> Period).
        self.name = name.split(separator: ":").last.map(String.init) ?? name
        self.attributes = attributes
    }

    func child(_ n: String) -> XMLElementNode? { children.first { $0.name == n } }
    func all(_ n: String) -> [XMLElementNode] { children.filter { $0.name == n } }
    subscript(_ a: String) -> String? { attributes[a] }

    func descendants(_ n: String) -> [XMLElementNode] {
        var out: [XMLElementNode] = []
        for c in children {
            if c.name == n { out.append(c) }
            out.append(contentsOf: c.descendants(n))
        }
        return out
    }
}

private final class TreeBuilder: NSObject, XMLParserDelegate {
    var root: XMLElementNode?
    private var stack: [XMLElementNode] = []

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let node = XMLElementNode(name: elementName, attributes: attributeDict)
        node.parent = stack.last
        stack.last?.children.append(node)
        if root == nil { root = node }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }
}

struct DASHManifest {
    var isLive: Bool
    var duration: Double
    var isDRM: Bool
    var videos: [DASHTrack]
    var audios: [DASHTrack]
    var subtitles: [DASHTrack]
}

enum DASHParserError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        if case .invalid(let m) = self { return "Manifeste DASH invalide : \(m)" }
        return nil
    }
}

enum DASHParser {
    static let drmSchemes = [
        "edef8ba9-79d6-4ace-a3c8-27dcd51d21ed", // Widevine
        "9a04f079-9840-4286-ab92-e65be0885f95", // PlayReady
        "94ce86fb-07ff-4f43-adb8-93d2fa968ca2", // FairPlay
        "e2719d58-a985-b3c9-781a-b030af78d30e", // ClearKey
        "1077efec-c0b2-4d02-ace3-3c1e52e2fb4b", // ClearKey (W3C)
        "urn:mpeg:dash:mp4protection:2011",     // CENC
        "widevine", "playready", "fairplay", "clearkey"
    ]

    static func hasDRM(_ node: XMLElementNode) -> Bool {
        let cps = (node.name == "ContentProtection" ? [node] : []) + node.descendants("ContentProtection")
        return cps.contains { cp in
            let scheme = (cp["schemeIdUri"] ?? "").lowercased()
            return drmSchemes.contains { scheme.contains($0) }
        }
    }

    /// Durée ISO 8601 (PT1H2M3.5S, P1DT1S) -> secondes.
    static func duration(_ s: String?) -> Double {
        guard let s, s.hasPrefix("P") else { return 0 }
        var total = 0.0
        var number = ""
        var inTime = false
        for ch in s.dropFirst() {
            switch ch {
            case "T": inTime = true
            case "D": total += (Double(number) ?? 0) * 86400; number = ""
            case "H": total += (Double(number) ?? 0) * 3600; number = ""
            case "M": total += (Double(number) ?? 0) * (inTime ? 60 : 2_592_000); number = ""
            case "S": total += Double(number) ?? 0; number = ""
            case "Y": total += (Double(number) ?? 0) * 31_536_000; number = ""
            default: number.append(ch)
            }
        }
        return total
    }

    static func fillTemplate(_ tpl: String, id: String, bandwidth: Int, number: Int, time: Int64) -> String {
        var out = ""
        var i = tpl.startIndex
        while i < tpl.endIndex {
            let ch = tpl[i]
            guard ch == "$" else { out.append(ch); i = tpl.index(after: i); continue }
            guard let close = tpl[tpl.index(after: i)...].firstIndex(of: "$") else { out.append(ch); i = tpl.index(after: i); continue }
            let token = String(tpl[tpl.index(after: i)..<close])
            i = tpl.index(after: close)
            if token.isEmpty { out.append("$"); continue }
            let parts = token.split(separator: "%", maxSplits: 1)
            let name = String(parts[0])
            var width = 0
            if parts.count == 2 {
                let fmt = parts[1] // "05d"
                width = Int(fmt.drop(while: { $0 == "0" }).dropLast()) ?? 0
            }
            let value: String
            switch name {
            case "RepresentationID": value = id
            case "Number": value = String(number)
            case "Time": value = String(time)
            case "Bandwidth": value = String(bandwidth)
            default: value = "$\(token)$"
            }
            out += value.count < width ? String(repeating: "0", count: width - value.count) + value : value
        }
        return out
    }

    private static func baseURL(of node: XMLElementNode, parent: URL) -> URL {
        if let b = node.child("BaseURL")?.text.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty,
           let u = URL(string: b, relativeTo: parent)?.absoluteURL { return u }
        return parent
    }

    private static func range(_ s: String?) -> ByteRange? {
        guard let s else { return nil }
        let p = s.split(separator: "-").compactMap { Int64($0) }
        guard p.count == 2 else { return nil }
        return ByteRange(offset: p[0], length: p[1] - p[0] + 1)
    }

    private static func segments(rep: XMLElementNode, set: XMLElementNode, period: XMLElementNode,
                                 base: URL, periodDuration: Double) -> (SegmentRef?, [SegmentRef]) {
        let id = rep["id"] ?? ""
        let bandwidth = Int(rep["bandwidth"] ?? "") ?? 0
        let tpls = [rep.child("SegmentTemplate"), set.child("SegmentTemplate"), period.child("SegmentTemplate")].compactMap { $0 }
        if !tpls.isEmpty {
            func get(_ n: String) -> String? { tpls.lazy.compactMap { $0[n] }.first }
            let timescale = Double(get("timescale") ?? "1") ?? 1
            let startNumber = Int(get("startNumber") ?? "1") ?? 1
            let media = get("media") ?? ""
            var initRef: SegmentRef?
            if let i = get("initialization"),
               let u = URL(string: fillTemplate(i, id: id, bandwidth: bandwidth, number: startNumber, time: 0), relativeTo: base)?.absoluteURL {
                initRef = SegmentRef(url: u, range: nil, duration: 0)
            }
            var refs: [SegmentRef] = []
            if let timeline = tpls.lazy.compactMap({ $0.child("SegmentTimeline") }).first {
                var time: Int64 = 0
                var number = startNumber
                let ss = timeline.all("S")
                for (idx, s) in ss.enumerated() {
                    if let t = s["t"].flatMap({ Int64($0) }) { time = t }
                    let d = Int64(s["d"] ?? "") ?? 0
                    guard d > 0 else { continue }
                    var r = Int(s["r"] ?? "0") ?? 0
                    if r < 0 {
                        let next: Int64 = (idx + 1 < ss.count ? ss[idx + 1]["t"].flatMap { Int64($0) } : nil)
                            ?? Int64(periodDuration * timescale)
                        r = max(0, Int(ceil(Double(next - time) / Double(d))) - 1)
                    }
                    for _ in 0...r {
                        if let u = URL(string: fillTemplate(media, id: id, bandwidth: bandwidth, number: number, time: time), relativeTo: base)?.absoluteURL {
                            refs.append(SegmentRef(url: u, range: nil, duration: Double(d) / timescale))
                        }
                        time += d
                        number += 1
                    }
                }
            } else if let dur = Double(get("duration") ?? ""), dur > 0, periodDuration > 0 {
                let segDur = dur / timescale
                let count = Int(ceil(periodDuration / segDur))
                for n in 0..<count {
                    if let u = URL(string: fillTemplate(media, id: id, bandwidth: bandwidth, number: startNumber + n, time: Int64(Double(n) * dur)), relativeTo: base)?.absoluteURL {
                        refs.append(SegmentRef(url: u, range: nil, duration: segDur))
                    }
                }
            }
            return (initRef, refs)
        }
        if let list = rep.child("SegmentList") ?? set.child("SegmentList") {
            var initRef: SegmentRef?
            if let i = list.child("Initialization") {
                let u = i["sourceURL"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL } ?? base
                initRef = SegmentRef(url: u, range: range(i["range"]), duration: 0)
            }
            let ts = Double(list["timescale"] ?? "1") ?? 1
            let d = (Double(list["duration"] ?? "0") ?? 0) / ts
            let refs = list.all("SegmentURL").map { s in
                SegmentRef(url: s["media"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL } ?? base,
                           range: range(s["mediaRange"]), duration: d)
            }
            return (initRef, refs)
        }
        // SegmentBase / BaseURL seul : fichier unique.
        return (nil, [SegmentRef(url: base, range: nil, duration: periodDuration)])
    }

    static func parse(data: Data, url: URL) throws -> DASHManifest {
        let builder = TreeBuilder()
        let parser = XMLParser(data: data)
        parser.delegate = builder
        parser.shouldProcessNamespaces = false
        guard parser.parse(), let mpd = builder.root, mpd.name == "MPD" else {
            throw DASHParserError.invalid(parser.parserError?.localizedDescription ?? "racine MPD absente")
        }
        guard let period = mpd.child("Period") else { throw DASHParserError.invalid("aucune Period") }
        let isLive = (mpd["type"] ?? "static") == "dynamic"
        let mpdBase = baseURL(of: mpd, parent: url)
        let periodBase = baseURL(of: period, parent: mpdBase)
        let dur = duration(period["duration"]) > 0 ? duration(period["duration"]) : duration(mpd["mediaPresentationDuration"])

        var videos: [DASHTrack] = [], audios: [DASHTrack] = [], texts: [DASHTrack] = []
        for set in period.all("AdaptationSet") {
            let setBase = baseURL(of: set, parent: periodBase)
            let setMime = set["mimeType"] ?? ""
            let setType = set["contentType"] ?? setMime.split(separator: "/").first.map(String.init) ?? ""
            let setDRM = set.child("ContentProtection") != nil && hasDRM(set)
            let label = set.child("Label")?.text.trimmingCharacters(in: .whitespacesAndNewlines)
            for rep in set.all("Representation") {
                let mime = rep["mimeType"] ?? setMime
                let codecs = rep["codecs"] ?? set["codecs"]
                var type = setType.isEmpty ? (mime.split(separator: "/").first.map(String.init) ?? "") : setType
                if type.isEmpty, let c = codecs {
                    if ["avc", "hev", "hvc", "vp9", "vp09", "av01"].contains(where: { c.hasPrefix($0) }) { type = "video" }
                    else if ["mp4a", "ac-3", "ec-3", "opus"].contains(where: { c.hasPrefix($0) }) { type = "audio" }
                }
                if mime == "text/vtt" || mime == "application/ttml+xml" || type == "text" { type = "text" }
                let repBase = baseURL(of: rep, parent: setBase)
                let (initRef, refs) = segments(rep: rep, set: set, period: period, base: repBase, periodDuration: dur)
                let channels = (rep.child("AudioChannelConfiguration") ?? set.child("AudioChannelConfiguration"))?["value"]
                let kind: DASHTrack.Kind
                switch type {
                case "video": kind = .video
                case "audio": kind = .audio
                case "text": kind = .text
                default: continue
                }
                let track = DASHTrack(
                    id: rep["id"] ?? UUID().uuidString,
                    kind: kind,
                    bandwidth: Int(rep["bandwidth"] ?? "") ?? 0,
                    width: Int(rep["width"] ?? set["width"] ?? ""),
                    height: Int(rep["height"] ?? set["height"] ?? ""),
                    codecs: codecs,
                    mimeType: mime,
                    language: rep["lang"] ?? set["lang"],
                    label: label,
                    channels: channels,
                    isDRM: setDRM || hasDRM(rep),
                    initSegment: initRef,
                    segments: refs)
                switch kind {
                case .video: videos.append(track)
                case .audio: audios.append(track)
                case .text: texts.append(track)
                }
            }
        }
        videos.sort { ($0.height ?? 0, $0.bandwidth) > ($1.height ?? 0, $1.bandwidth) }
        audios.sort { $0.bandwidth > $1.bandwidth }
        return DASHManifest(isLive: isLive, duration: dur, isDRM: hasDRM(mpd) || videos.contains { $0.isDRM },
                            videos: videos, audios: audios, subtitles: texts)
    }

    /// Une piste par (langue, label, famille de codec) : la meilleure.
    static func distinctAudios(_ audios: [DASHTrack]) -> [DASHTrack] {
        var best: [String: DASHTrack] = [:]
        var order: [String] = []
        for a in audios {
            let fam = (a.codecs ?? "").split(separator: ".").first.map(String.init) ?? ""
            let key = "\(a.language ?? "und")|\(a.label ?? "")|\(fam)"
            if let existing = best[key] {
                if a.bandwidth > existing.bandwidth { best[key] = a }
            } else {
                best[key] = a
                order.append(key)
            }
        }
        return order.compactMap { best[$0] }
    }
}
