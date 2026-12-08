import Foundation
import WebKit
import Combine

/// Proxy faible : WKUserContentController retient fortement ses handlers.
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: BrowserTab?
    init(_ target: BrowserTab) { self.target = target }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body
        MainActor.assumeIsolated { target?.receiveDetection(body) }
    }
}

enum DetectorScript {
    static let source: String? = {
        guard let url = Bundle.main.url(forResource: "detector", withExtension: "js", subdirectory: "SGResources") else {
            assertionFailure("detector.js absent : lancer `node tools/sync-shared.mjs`")
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }()
}

/// Un onglet du navigateur intégré.
@MainActor
final class BrowserTab: NSObject, ObservableObject, Identifiable {
    let id = UUID()
    let webView: WKWebView
    @Published var title = ""
    @Published var url: URL?
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var streams: [DetectedStream] = []
    @Published var blockedPopups = 0

    private var observations: [NSKeyValueObservation] = []

    init(url: URL?) {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.preferredContentMode = .mobile

        let controller = WKUserContentController()
        if let source = DetectorScript.source {
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        controller.addUserScript(WKUserScript(source: ContentBlockerManager.cosmeticScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController = controller

        webView = WKWebView(frame: .zero, configuration: config)
        webView.allowsBackForwardNavigationGestures = true
        webView.isInspectable = true
        webView.backgroundColor = .black
        webView.isOpaque = false
        super.init()

        controller.add(WeakScriptMessageHandler(self), contentWorld: .page, name: "streamgrab")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        ContentBlockerManager.shared.apply(to: controller, host: url?.host)
        observe()
        if let url { load(url) }
    }

    deinit {
        observations.forEach { $0.invalidate() }
    }

    private func observe() {
        func bind<T>(_ kp: KeyPath<WKWebView, T>, _ apply: @escaping @MainActor (BrowserTab, T) -> Void) {
            observations.append(webView.observe(kp, options: [.initial, .new]) { [weak self] wv, _ in
                let value = wv[keyPath: kp]
                Task { @MainActor in if let self { apply(self, value) } }
            })
        }
        bind(\.title) { $0.title = $1 ?? "" }
        bind(\.url) { $0.url = $1 }
        bind(\.canGoBack) { $0.canGoBack = $1 }
        bind(\.canGoForward) { $0.canGoForward = $1 }
        bind(\.isLoading) { $0.isLoading = $1 }
        bind(\.estimatedProgress) { $0.progress = $1 }
    }

    // MARK: navigation

    func load(_ url: URL) {
        ContentBlockerManager.shared.apply(to: webView.configuration.userContentController, host: url.host)
        webView.load(URLRequest(url: url))
    }

    func load(input: String) {
        guard let url = BrowserTab.url(from: input) else { return }
        load(url)
    }

    static func url(from input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let u = URL(string: text), let scheme = u.scheme?.lowercased(), ["http", "https", "about", "file"].contains(scheme) {
            return u
        }
        if !text.contains(" "), text.contains("."), let u = URL(string: "https://" + text), u.host != nil {
            return u
        }
        let engine = Prefs.defaults.string(forKey: Prefs.searchEngine) ?? "https://duckduckgo.com/?q=%s"
        let q = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
        return URL(string: engine.replacingOccurrences(of: "%s", with: q))
    }

    func reloadApplyingRules() {
        ContentBlockerManager.shared.apply(to: webView.configuration.userContentController, host: url?.host)
        webView.reload()
    }

    // MARK: détection

    fileprivate func receiveDetection(_ body: Any) {
        guard let stream = DetectedStream(message: body, fallbackTitle: title.isEmpty ? nil : title, fallbackPage: url) else { return }
        if let idx = streams.firstIndex(where: { $0.id == stream.id }) {
            if streams[idx].posterURL == nil, let p = stream.posterURL { streams[idx].posterURL = p }
            return
        }
        streams.append(stream)
    }
}

extension BrowserTab: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.targetFrame?.isMainFrame == true, let host = navigationAction.request.url?.host {
            ContentBlockerManager.shared.apply(to: webView.configuration.userContentController, host: host)
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // Nouvelle page principale : on oublie les flux de la précédente.
        streams.removeAll()
        blockedPopups = 0
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // target=_blank / window.open : on reste dans l'onglet courant.
        let popupBlocker = Prefs.defaults.bool(forKey: Prefs.popupBlocker)
        if navigationAction.navigationType == .linkActivated || !popupBlocker {
            webView.load(navigationAction.request)
        } else {
            blockedPopups += 1
        }
        return nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {}

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }
}
