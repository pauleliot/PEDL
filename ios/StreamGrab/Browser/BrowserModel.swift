import Foundation
import Combine

@MainActor
final class BrowserModel: ObservableObject {
    @Published private(set) var tabs: [BrowserTab] = []
    @Published var selectedID: UUID?

    private var tabSubscriptions: [UUID: AnyCancellable] = [:]

    init() {
        newTab(url: nil)
    }

    var current: BrowserTab {
        if let id = selectedID, let t = tabs.first(where: { $0.id == id }) { return t }
        return tabs[0]
    }

    @discardableResult
    func newTab(url: URL?) -> BrowserTab {
        let tab = BrowserTab(url: url)
        tabs.append(tab)
        selectedID = tab.id
        // Répercute les changements de l'onglet (titre, flux…) sur les vues qui observent le modèle.
        tabSubscriptions[tab.id] = tab.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        return tab
    }

    func close(_ tab: BrowserTab) {
        tabSubscriptions[tab.id] = nil
        tab.webView.stopLoading()
        tabs.removeAll { $0.id == tab.id }
        if tabs.isEmpty { newTab(url: nil) }
        if selectedID == tab.id { selectedID = tabs.last?.id }
    }

    func select(_ tab: BrowserTab) { selectedID = tab.id }

    /// À appeler quand les listes adblock sont prêtes ou que les réglages changent.
    func applyContentRules() {
        for tab in tabs {
            ContentBlockerManager.shared.apply(to: tab.webView.configuration.userContentController, host: tab.url?.host)
        }
    }

    func reloadAllApplyingRules() {
        tabs.forEach { $0.reloadApplyingRules() }
    }
}
