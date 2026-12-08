import Foundation

/// Vérifie la dernière release GitHub du dépôt et la compare à la version installée.
@MainActor
@Observable
final class UpdateChecker {
    static let shared = UpdateChecker()

    static let repository = "pauleliot/PEDL"
    static var repositoryURL: URL { URL(string: "https://github.com/\(repository)")! }
    static var releasesURL: URL { URL(string: "https://github.com/\(repository)/releases")! }
    /// Source au format AltStore (Krava, SideStore, Feather, ESign…) — branche "dist", toujours à jour.
    static var sourceURL: URL { URL(string: "https://raw.githubusercontent.com/\(repository)/dist/streamgrab-ios-source.json")! }
    static var latestIPAURL: URL { URL(string: "https://raw.githubusercontent.com/\(repository)/dist/StreamGrab.ipa")! }

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String, page: URL, ipa: URL?)
        case failed(String)
    }

    private(set) var state: State = .idle
    private(set) var lastCheck: Date?

    var currentVersion: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "\(v) (\(b))"
    }

    var isUpdateAvailable: Bool {
        if case .available = state { return true }
        return false
    }

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
        let tag_name: String
        let html_url: URL
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    /// - Parameter quiet: n'affiche pas d'erreur (vérification automatique au lancement).
    func check(quiet: Bool = false) async {
        if state == .checking { return }
        let previous = state
        state = .checking
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repository)/releases/latest")!, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("StreamGrab-iOS", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if http.statusCode == 404 { state = .upToDate; lastCheck = Date(); return } // aucune release publiée
            guard (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
            let release = try JSONDecoder().decode(Release.self, from: data)
            let remote = release.tag_name.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            let local = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
            if Self.compare(remote, local) == .orderedDescending {
                let ipa = release.assets.first { $0.name.hasSuffix(".ipa") }?.browser_download_url
                state = .available(version: remote, page: release.html_url, ipa: ipa)
            } else {
                state = .upToDate
            }
            lastCheck = Date()
        } catch {
            state = quiet ? previous : .failed(error.localizedDescription)
        }
    }

    /// Compare deux versions "1.2.10" numériquement, composant par composant.
    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}
