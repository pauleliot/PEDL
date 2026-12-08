import SwiftUI

struct BrowserView: View {
    @EnvironmentObject private var browser: BrowserModel

    var body: some View {
        // Vue interne observant directement l'onglet courant.
        BrowserTabView(tab: browser.current)
            .id(browser.current.id)
    }
}

private struct BrowserTabView: View {
    @EnvironmentObject private var browser: BrowserModel
    @ObservedObject var tab: BrowserTab
    @State private var address = ""
    @State private var showStreams = false
    @State private var showTabs = false
    @FocusState private var addressFocused: Bool
    @AppStorage(Prefs.adblockEnabled) private var adblockEnabled = true

    var body: some View {
        VStack(spacing: 0) {
            addressBar
            if tab.isLoading {
                ProgressView(value: tab.progress)
                    .progressViewStyle(.linear)
                    .tint(Theme.accent)
                    .frame(height: 2)
            } else {
                Divider().opacity(0.3)
            }
            ZStack(alignment: .bottomTrailing) {
                WebViewContainer(webView: tab.webView)
                if tab.url == nil {
                    StartPageView { tab.load($0) }
                }
                if !tab.streams.isEmpty {
                    streamsFab.padding(16)
                }
            }
            toolbar
        }
        .background(Color.black)
        .sheet(isPresented: $showStreams) {
            DetectedStreamsSheet(tab: tab)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showTabs) {
            TabsOverview()
        }
        .onAppear { address = tab.url?.absoluteString ?? "" }
        .onChange(of: tab.url) { _, new in if !addressFocused { address = new?.absoluteString ?? "" } }
    }

    private var addressBar: some View {
        HStack(spacing: 8) {
            Image(systemName: tab.url?.scheme == "https" ? "lock.fill" : "globe")
                .foregroundStyle(.secondary)
                .font(.footnote)
            TextField("Rechercher ou saisir une adresse", text: $address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.webSearch)
                .submitLabel(.go)
                .focused($addressFocused)
                .onSubmit { tab.load(input: address) }
                .onChange(of: addressFocused) { _, focused in
                    if focused { DispatchQueue.main.async { UIApplication.shared.sendAction(#selector(UIResponder.selectAll(_:)), to: nil, from: nil, for: nil) } }
                }
            if addressFocused && !address.isEmpty {
                Button { address = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
            } else if tab.isLoading {
                Button { tab.webView.stopLoading() } label: { Image(systemName: "xmark") }
            } else if tab.url != nil {
                Button { tab.webView.reload() } label: { Image(systemName: "arrow.clockwise") }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var streamsFab: some View {
        Button { showStreams = true } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                Text("\(tab.streams.count) vidéo\(tab.streams.count > 1 ? "s" : "")")
                    .fontWeight(.semibold)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Theme.accent, in: Capsule())
            .foregroundStyle(.white)
            .shadow(radius: 8)
        }
        .transition(.scale.combined(with: .opacity))
    }

    private var toolbar: some View {
        HStack {
            Button { tab.webView.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!tab.canGoBack)
            Spacer()
            Button { tab.webView.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!tab.canGoForward)
            Spacer()
            Button { showStreams = true } label: {
                Image(systemName: "film.stack")
                    .overlay(alignment: .topTrailing) {
                        if !tab.streams.isEmpty {
                            Text("\(tab.streams.count)")
                                .font(.caption2.bold())
                                .padding(4)
                                .background(Theme.accent, in: Circle())
                                .foregroundStyle(.white)
                                .offset(x: 10, y: -10)
                        }
                    }
            }
            Spacer()
            Menu {
                if let host = tab.url?.host {
                    let allowed = ContentBlockerManager.shared.isAllowlisted(host)
                    Button(allowed ? "Réactiver le bloqueur sur \(host)" : "Désactiver le bloqueur sur \(host)") {
                        ContentBlockerManager.shared.setAllowlisted(host, !allowed)
                        tab.reloadApplyingRules()
                    }
                }
                Toggle("Bloqueur de pubs", isOn: $adblockEnabled)
                    .onChange(of: adblockEnabled) { _, _ in browser.reloadAllApplyingRules() }
                if tab.blockedPopups > 0 {
                    Text("\(tab.blockedPopups) pop-up(s) bloquée(s)")
                }
                if let url = tab.url {
                    ShareLink(item: url) { Label("Partager la page", systemImage: "square.and.arrow.up") }
                }
            } label: {
                Image(systemName: adblockEnabled && !ContentBlockerManager.shared.isAllowlisted(tab.url?.host) ? "shield.lefthalf.filled" : "shield.slash")
            }
            Spacer()
            Button { showTabs = true } label: {
                Image(systemName: "square.on.square")
                    .overlay {
                        Text("\(browser.tabs.count)").font(.system(size: 9, weight: .bold)).offset(x: 2, y: 2)
                    }
            }
        }
        .font(.title3)
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .background(.bar)
    }
}

/// Page d'accueil (onglet vide).
struct StartPageView: View {
    var open: (URL) -> Void

    private let shortcuts: [(String, String)] = [
        ("Exemples HLS Apple", "https://developer.apple.com/streaming/examples/"),
        ("Vecteurs de test DASH", "https://reference.dashif.org/dash.js/latest/samples/dash-if-reference-player/index.html"),
        ("DuckDuckGo", "https://duckduckgo.com")
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                Image(systemName: "play.rectangle.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(Theme.accent)
                    .padding(.top, 60)
                Text("StreamGrab")
                    .font(.largeTitle.bold())
                Text("Naviguez jusqu'à une vidéo et lancez la lecture : les flux détectés apparaissent en bas à droite.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                VStack(spacing: 10) {
                    ForEach(shortcuts, id: \.1) { item in
                        Button { if let u = URL(string: item.1) { open(u) } } label: {
                            HStack {
                                Text(item.0)
                                Spacer()
                                Image(systemName: "arrow.up.right")
                            }
                            .padding()
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }
}

/// Vue d'ensemble des onglets.
struct TabsOverview: View {
    @EnvironmentObject private var browser: BrowserModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                    ForEach(browser.tabs) { tab in
                        TabCard(tab: tab, selected: tab.id == browser.current.id) {
                            browser.select(tab); dismiss()
                        } onClose: {
                            browser.close(tab)
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Onglets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { browser.newTab(url: nil); dismiss() } label: { Image(systemName: "plus") }
                }
                ToolbarItem(placement: .topBarTrailing) { Button("OK") { dismiss() } }
            }
        }
    }
}

private struct TabCard: View {
    @ObservedObject var tab: BrowserTab
    let selected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(tab.title.isEmpty ? "Nouvel onglet" : tab.title)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Button(action: onClose) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                }
                Text(tab.url?.host ?? "")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !tab.streams.isEmpty {
                    Label("\(tab.streams.count) flux", systemImage: "film")
                        .font(.caption2)
                        .foregroundStyle(Theme.accent)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(height: 110)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? Theme.accent : .clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
    }
}
