import SwiftUI
import SwiftData
import AVFoundation

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        BackgroundSessionEvents.shared.store(identifier: identifier, handler: completionHandler)
    }
}

@main
struct StreamGrabApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var downloads = DownloadManager.shared
    @StateObject private var browser = BrowserModel()

    init() {
        Prefs.registerDefaults()
        // Crée Documents/StreamGrab dès le lancement : le dossier de l'app apparaît ainsi
        // tout de suite dans l'app Fichiers (Sur mon iPhone > StreamGrab).
        _ = FilePaths.downloads
        // Lecture audio en arrière-plan / Picture in Picture.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(downloads)
                .environmentObject(browser)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .task {
                    downloads.restore()
                    Task { await UpdateChecker.shared.check(quiet: true) }
                    await ContentBlockerManager.shared.prepare()
                    browser.applyContentRules()
                }
        }
        .modelContainer(Persistence.container)
    }
}

struct RootView: View {
    @Environment(DownloadManager.self) private var downloads
    @State private var tab: Tab = .browser

    enum Tab: Hashable { case browser, downloads, settings }

    var body: some View {
        TabView(selection: $tab) {
            BrowserView()
                .tabItem { Label("Navigateur", systemImage: "globe") }
                .tag(Tab.browser)
            LibraryView()
                .tabItem { Label("Téléchargements", systemImage: "arrow.down.circle") }
                .badge(downloads.activeCount)
                .tag(Tab.downloads)
            SettingsView()
                .tabItem { Label("Réglages", systemImage: "gearshape") }
                .badge(UpdateChecker.shared.isUpdateAvailable ? Text("1") : nil)
                .tag(Tab.settings)
        }
        .onReceive(NotificationCenter.default.publisher(for: .streamGrabShowDownloads)) { _ in
            tab = .downloads
        }
    }
}

extension Notification.Name {
    static let streamGrabShowDownloads = Notification.Name("StreamGrabShowDownloads")
}

enum Theme {
    static let accent = Color(red: 0.898, green: 0.035, blue: 0.078)
    static let card = Color(white: 0.12)
}
