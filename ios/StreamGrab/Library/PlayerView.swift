import SwiftUI
import AVKit

/// Écran de lecture plein écran avec bouton de fermeture.
struct PlayerScreen: View {
    let item: DownloadItem
    @Environment(\.dismiss) private var dismiss
    @State private var url: URL?
    @State private var error: String?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            if let url {
                PlayerView(item: item, url: url, onFinish: { dismiss() })
                    .ignoresSafeArea()
            } else if let error {
                Text(error).foregroundStyle(.orange).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .padding(12)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .padding(.leading, 16)
            .padding(.top, 8)
        }
        .statusBarHidden()
        .task {
            guard let local = item.localURL else { error = "Fichier introuvable"; return }
            if item.isOfflineHLS {
                // HLS hors ligne : servi par le mini serveur local (AVPlayer ne lit pas un HLS en file://).
                do { url = try await LocalHLSServer.shared.playbackURL(for: local) }
                catch { self.error = "Lecture impossible : \(error.localizedDescription)" }
            } else {
                url = local
            }
        }
    }
}

/// AVPlayerViewController : choix audio / sous-titres natif, PiP, AirPlay, reprise à la dernière position.
struct PlayerView: UIViewControllerRepresentable {
    let item: DownloadItem
    let url: URL
    var onFinish: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(item: item, onFinish: onFinish) }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        let player = AVPlayer(playerItem: AVPlayerItem(asset: AVURLAsset(url: url)))
        controller.player = player
        context.coordinator.attach(player: player)
        let start = item.playbackPosition
        if start > 5, item.durationSeconds <= 0 || start < item.durationSeconds - 10 {
            player.seek(to: CMTime(seconds: start, preferredTimescale: 600))
        }
        player.play()
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.saveAndStop()
    }

    @MainActor
    final class Coordinator: NSObject {
        let item: DownloadItem
        let onFinish: () -> Void
        private var player: AVPlayer?
        private var observer: Any?
        private var endObserver: NSObjectProtocol?

        init(item: DownloadItem, onFinish: @escaping () -> Void) {
            self.item = item
            self.onFinish = onFinish
        }

        func attach(player: AVPlayer) {
            self.player = player
            observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 5, preferredTimescale: 1), queue: .main) { [weak self] time in
                MainActor.assumeIsolated { self?.save(time.seconds) }
            }
            endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.save(0)
                    self?.onFinish()
                }
            }
        }

        private func save(_ seconds: Double) {
            guard seconds.isFinite else { return }
            DownloadManager.shared.savePlaybackPosition(item, seconds: seconds)
        }

        func saveAndStop() {
            if let player {
                let t = player.currentTime().seconds
                // Si on a fini la vidéo, la position a déjà été remise à 0.
                if item.playbackPosition != 0 || t < item.durationSeconds - 10 { save(t) }
                player.pause()
                if let observer { player.removeTimeObserver(observer) }
            }
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            observer = nil
            endObserver = nil
            player = nil
        }
    }
}
