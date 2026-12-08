import Foundation
import WebKit

/// Bloqueur de publicités natif WebKit : compile les listes JSON embarquées
/// (SGResources/Blocklists/*.json) en WKContentRuleList, mises en cache par WebKit.
@MainActor
final class ContentBlockerManager {
    static let shared = ContentBlockerManager()

    private(set) var ruleLists: [WKContentRuleList] = []
    private(set) var isReady = false
    private(set) var lastError: String?
    private(set) var ruleFileCount = 0
    private let store = WKContentRuleListStore.default()!

    var isEnabled: Bool { Prefs.defaults.bool(forKey: Prefs.adblockEnabled) }

    var allowlist: [String] {
        (Prefs.defaults.string(forKey: Prefs.adblockAllowlist) ?? "")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
    }

    func isAllowlisted(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return allowlist.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    func setAllowlisted(_ host: String, _ allowed: Bool) {
        var list = allowlist.filter { $0 != host.lowercased() }
        if allowed { list.append(host.lowercased()) }
        Prefs.defaults.set(list.joined(separator: "\n"), forKey: Prefs.adblockAllowlist)
    }

    private func blocklistFiles() -> [URL] {
        guard let dir = Bundle.main.url(forResource: "Blocklists", withExtension: nil, subdirectory: "SGResources") else { return [] }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func identifier(for file: URL) -> String {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "sg-\(file.deletingPathExtension().lastPathComponent)-\(size)-\(build)"
    }

    private func lookUp(_ id: String) async -> WKContentRuleList? {
        await withCheckedContinuation { cont in
            store.lookUpContentRuleList(forIdentifier: id) { list, _ in cont.resume(returning: list) }
        }
    }

    private func compile(_ id: String, json: String) async throws -> WKContentRuleList? {
        try await withCheckedThrowingContinuation { cont in
            store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json) { list, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: list) }
            }
        }
    }

    private func removeStale(keeping ids: Set<String>) async {
        let existing: [String] = await withCheckedContinuation { cont in
            store.getAvailableContentRuleListIdentifiers { cont.resume(returning: $0 ?? []) }
        }
        for id in existing where id.hasPrefix("sg-") && !ids.contains(id) {
            store.removeContentRuleList(forIdentifier: id) { _ in }
        }
    }

    /// Compile (ou récupère du cache) toutes les listes. Idempotent.
    func prepare(force: Bool = false) async {
        if isReady && !force { return }
        var lists: [WKContentRuleList] = []
        var ids = Set<String>()
        lastError = nil
        let files = blocklistFiles()
        for file in files {
            let id = identifier(for: file)
            ids.insert(id)
            if !force, let cached = await lookUp(id) {
                lists.append(cached)
                continue
            }
            do {
                let json = try String(contentsOf: file, encoding: .utf8)
                if let compiled = try await compile(id, json: json) { lists.append(compiled) }
            } catch {
                lastError = "\(file.lastPathComponent) : \(error.localizedDescription)"
            }
        }
        await removeStale(keeping: ids)
        ruleLists = lists
        ruleFileCount = files.count
        isReady = true
    }

    /// Applique (ou retire) les règles sur un contrôleur selon l'état global et la liste blanche.
    func apply(to controller: WKUserContentController, host: String?) {
        controller.removeAllContentRuleLists()
        guard isEnabled, !isAllowlisted(host) else { return }
        ruleLists.forEach { controller.add($0) }
    }

    /// Petit nettoyage cosmétique complémentaire (bandeaux "désactivez votre bloqueur", overlays vides).
    static let cosmeticScript = """
    (function(){
      var css = '[class*="adblock-notice"],[id*="adblock-notice"],[class*="ad-overlay"],.video-ads,.ytp-ad-module{display:none!important}';
      function add(){ if(!document.head){ return setTimeout(add, 50); } var s=document.createElement('style'); s.textContent=css; document.head.appendChild(s); }
      add();
    })();
    """
}
