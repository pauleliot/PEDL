import SwiftUI
import WebKit

struct SettingsView: View {
    @EnvironmentObject private var browser: BrowserModel
    @AppStorage(Prefs.adblockEnabled) private var adblockEnabled = true
    @AppStorage(Prefs.popupBlocker) private var popupBlocker = true
    @AppStorage(Prefs.adblockAllowlist) private var allowlist = ""
    @AppStorage(Prefs.wifiOnly) private var wifiOnly = false
    @AppStorage(Prefs.preferredMaxHeight) private var preferredMaxHeight = 0
    @AppStorage(Prefs.preferredAudioLanguage) private var preferredLanguage = "fr"
    @AppStorage(Prefs.dashParallelSegments) private var parallel = 6
    @AppStorage(Prefs.searchEngine) private var searchEngine = "https://duckduckgo.com/?q=%s"

    @State private var recompiling = false
    @State private var cleared = false

    private let languages = ["fr", "en", "es", "de", "it", "pt", "ja", "ko", "zh", "ar", "ru"]

    var body: some View {
        NavigationStack {
            Form {
                Section("Téléchargements") {
                    Picker("Qualité par défaut", selection: $preferredMaxHeight) {
                        Text("La meilleure").tag(0)
                        Text("2160p max").tag(2160)
                        Text("1080p max").tag(1080)
                        Text("720p max").tag(720)
                        Text("480p max").tag(480)
                        Text("360p max").tag(360)
                    }
                    Picker("Langue audio préférée", selection: $preferredLanguage) {
                        ForEach(languages, id: \.self) { code in
                            Text(Format.languageName(code) ?? code).tag(code)
                        }
                    }
                    Toggle("Wi-Fi uniquement", isOn: $wifiOnly)
                    Stepper("Segments DASH en parallèle : \(parallel)", value: $parallel, in: 1...12)
                }

                Section {
                    Toggle("Bloqueur de publicités", isOn: $adblockEnabled)
                        .onChange(of: adblockEnabled) { _, _ in browser.reloadAllApplyingRules() }
                    Toggle("Bloquer les pop-ups", isOn: $popupBlocker)
                    NavigationLink("Sites autorisés (liste blanche)") {
                        AllowlistEditor(text: $allowlist)
                            .onDisappear { browser.reloadAllApplyingRules() }
                    }
                    Button {
                        recompiling = true
                        Task {
                            await ContentBlockerManager.shared.prepare(force: true)
                            browser.reloadAllApplyingRules()
                            recompiling = false
                        }
                    } label: {
                        HStack {
                            Text("Recompiler les listes de filtres")
                            Spacer()
                            if recompiling { ProgressView() }
                        }
                    }
                    .disabled(recompiling)
                } header: {
                    Text("Bloqueur de publicités")
                } footer: {
                    let m = ContentBlockerManager.shared
                    Text("\(m.ruleLists.count) liste(s) active(s) sur \(m.ruleFileCount). Les listes (EasyList, EasyPrivacy, Liste FR) sont mises à jour à chaque build de l'app."
                         + (m.lastError.map { "\nErreur : \($0)" } ?? ""))
                }

                Section("Navigateur") {
                    Picker("Moteur de recherche", selection: $searchEngine) {
                        Text("DuckDuckGo").tag("https://duckduckgo.com/?q=%s")
                        Text("Google").tag("https://www.google.com/search?q=%s")
                        Text("Bing").tag("https://www.bing.com/search?q=%s")
                        Text("Qwant").tag("https://www.qwant.com/?q=%s")
                        Text("Startpage").tag("https://www.startpage.com/do/search?q=%s")
                    }
                    Button(role: .destructive) {
                        let types = WKWebsiteDataStore.allWebsiteDataTypes()
                        WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) {
                            cleared = true
                        }
                    } label: {
                        Text(cleared ? "Données effacées ✓" : "Effacer cookies, cache et historique")
                    }
                }

                UpdatesSection()

                Section("À propos") {
                    LabeledContent("Version", value: UpdateChecker.shared.currentVersion)
                    Link(destination: UpdateChecker.repositoryURL) {
                        Label("Code source sur GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
                    }
                    Text("StreamGrab ne contourne aucune protection DRM. Téléchargez uniquement des contenus que vous avez le droit de conserver.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Réglages")
        }
    }
}

/// Mises à jour : vérification de la dernière release GitHub + liens d'installation.
private struct UpdatesSection: View {
    private var checker: UpdateChecker { UpdateChecker.shared }
    @State private var copied: String?

    var body: some View {
        Section {
            switch checker.state {
            case .available(let version, let page, let ipa):
                Label("Version \(version) disponible", systemImage: "arrow.down.app.fill")
                    .foregroundStyle(Theme.accent)
                    .fontWeight(.semibold)
                Link(destination: page) { Label("Voir la release sur GitHub", systemImage: "safari") }
                if let ipa {
                    copyButton("Copier le lien de l'IPA", ipa.absoluteString)
                }
            case .upToDate:
                Label("StreamGrab est à jour", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            case .checking, .idle:
                EmptyView()
            }
            Button {
                Task { await checker.check() }
            } label: {
                HStack {
                    Text("Rechercher une mise à jour")
                    Spacer()
                    if checker.state == .checking { ProgressView() }
                }
            }
            .disabled(checker.state == .checking)
            copyButton("Copier l'URL de la source (AltStore / ESign…)", UpdateChecker.sourceURL.absoluteString)
            copyButton("Copier le lien de la dernière IPA", UpdateChecker.latestIPAURL.absoluteString)
        } header: {
            Text("Mises à jour")
        } footer: {
            Text("Chaque nouvelle version est publiée sur GitHub. Ajoutez l'URL de la source dans votre app d'installation (si elle gère les sources/dépôts) pour recevoir les mises à jour, ou réinstallez l'IPA depuis le lien. Vos téléchargements sont conservés lors d'une mise à jour si l'app est signée avec le même identifiant.")
        }
    }

    private func copyButton(_ title: String, _ value: String) -> some View {
        Button {
            UIPasteboard.general.string = value
            copied = value
        } label: {
            HStack {
                Text(title)
                Spacer()
                if copied == value { Image(systemName: "checkmark").foregroundStyle(.green) }
            }
        }
    }
}

private struct AllowlistEditor: View {
    @Binding var text: String

    var body: some View {
        Form {
            Section {
                TextEditor(text: $text)
                    .font(.body.monospaced())
                    .frame(minHeight: 240)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } footer: {
                Text("Un domaine par ligne (ex. exemple.com). Le bloqueur est désactivé sur ces sites et leurs sous-domaines.")
            }
        }
        .navigationTitle("Liste blanche")
    }
}
