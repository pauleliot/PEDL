import SwiftUI
import SwiftData

/// "Mes téléchargements", façon Netflix : en cours en haut, grille des vidéos disponibles hors ligne,
/// barre d'espace de stockage, lecture plein écran avec reprise.
struct LibraryView: View {
    @Environment(DownloadManager.self) private var downloads
    @Query(sort: \DownloadItem.createdAt, order: .reverse) private var items: [DownloadItem]
    @State private var playing: DownloadItem?
    @State private var confirmDelete: DownloadItem?

    private var active: [DownloadItem] { items.filter { $0.isActive || $0.state == .failed } }
    private var completed: [DownloadItem] { items.filter { $0.state == .completed } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    StorageBar(used: completed.reduce(0) { $0 + $1.sizeOnDisk })
                        .padding(.horizontal)

                    if items.isEmpty {
                        ContentUnavailableView("Aucun téléchargement",
                                               systemImage: "arrow.down.circle",
                                               description: Text("Les vidéos que vous téléchargez depuis le navigateur apparaîtront ici et resteront disponibles hors connexion."))
                            .padding(.top, 60)
                    }

                    if !active.isEmpty {
                        section("En cours") {
                            VStack(spacing: 10) {
                                ForEach(active) { item in
                                    ActiveRow(item: item, confirmDelete: $confirmDelete)
                                }
                            }
                            .padding(.horizontal)
                        }
                    }

                    if !completed.isEmpty {
                        section("Disponibles hors ligne") {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], spacing: 16) {
                                ForEach(completed) { item in
                                    PosterTile(item: item)
                                        .onTapGesture { if item.isPlayable { playing = item } }
                                        .contextMenu { tileMenu(item) }
                                }
                            }
                            .padding(.horizontal)
                        }
                    }
                }
                .padding(.vertical)
            }
            .background(Color.black)
            .navigationTitle("Téléchargements")
        }
        .fullScreenCover(item: $playing) { item in
            PlayerScreen(item: item)
        }
        .confirmationDialog("Supprimer ce téléchargement ?", isPresented: Binding(
            get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }), titleVisibility: .visible) {
            Button("Supprimer", role: .destructive) {
                if let item = confirmDelete { downloads.delete(item) }
                confirmDelete = nil
            }
        } message: {
            Text("Le fichier sera effacé de l'appareil.")
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.title3.bold()).padding(.horizontal)
            content()
        }
    }

    @ViewBuilder
    private func tileMenu(_ item: DownloadItem) -> some View {
        if item.isPlayable {
            Button { playing = item } label: { Label("Lire", systemImage: "play.fill") }
        }
        if let url = item.localURL, url.pathExtension.lowercased() != "movpkg" {
            ShareLink(item: url) { Label("Exporter / Partager", systemImage: "square.and.arrow.up") }
        }
        if let page = item.pageURL.flatMap(URL.init(string:)) {
            Link(destination: page) { Label("Ouvrir la page source", systemImage: "safari") }
        }
        Button(role: .destructive) { confirmDelete = item } label: { Label("Supprimer", systemImage: "trash") }
    }
}

/// Espace occupé par les vidéos / espace libre.
struct StorageBar: View {
    let used: Int64
    private var free: Int64 { FilePaths.freeSpace }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                let total = Double(max(used + free, 1))
                HStack(spacing: 0) {
                    Rectangle().fill(Theme.accent).frame(width: geo.size.width * Double(used) / total)
                    Rectangle().fill(Color(white: 0.3))
                }
            }
            .frame(height: 6)
            .clipShape(Capsule())
            HStack {
                Circle().fill(Theme.accent).frame(width: 8, height: 8)
                Text("StreamGrab : \(Format.bytes(used).isEmpty ? "0 o" : Format.bytes(used))")
                Spacer()
                Text("Libre : \(Format.bytes(free))")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

/// Vignette d'une vidéo téléchargée.
private struct PosterTile: View {
    let item: DownloadItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                Thumbnail(item: item)
                    .aspectRatio(16 / 9, contentMode: .fill)
                    .frame(maxWidth: .infinity)
                    .clipped()
                if item.durationSeconds > 0, item.playbackPosition > 5 {
                    GeometryReader { geo in
                        VStack {
                            Spacer()
                            Rectangle().fill(Theme.accent)
                                .frame(width: geo.size.width * min(1, item.playbackPosition / item.durationSeconds), height: 3)
                        }
                    }
                }
                if item.isPlayable {
                    Image(systemName: "play.circle.fill")
                        .font(.title)
                        .foregroundStyle(.white.opacity(0.9))
                        .shadow(radius: 4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .background(Color(white: 0.12))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Text(item.title).font(.footnote.weight(.semibold)).lineLimit(2)
            Text([item.qualityLabel.components(separatedBy: " · ").first ?? "", Format.duration(item.durationSeconds), Format.bytes(item.sizeOnDisk)]
                .filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption2)
                .foregroundStyle(.secondary)
            if !item.audioLabels.isEmpty {
                Text(item.audioLabels.joined(separator: ", "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

private struct Thumbnail: View {
    let item: DownloadItem
    var body: some View {
        if let url = item.thumbnailURL, let img = UIImage(contentsOfFile: url.path) {
            Image(uiImage: img).resizable().scaledToFill()
        } else {
            ZStack {
                LinearGradient(colors: [Color(white: 0.2), Color(white: 0.08)], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "film").font(.title).foregroundStyle(.secondary)
            }
        }
    }
}

/// Ligne d'un téléchargement en cours (progression circulaire, pause / reprise / annulation).
private struct ActiveRow: View {
    @Environment(DownloadManager.self) private var downloads
    let item: DownloadItem
    @Binding var confirmDelete: DownloadItem?

    var body: some View {
        HStack(spacing: 12) {
            Thumbnail(item: item)
                .frame(width: 96, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                HStack(spacing: 6) {
                    KindBadge(text: item.kind.label, color: KindBadge.color(for: item.kind))
                    Text(item.qualityLabel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(statusText).font(.caption2).foregroundStyle(item.state == .failed ? .orange : .secondary).lineLimit(2)
            }
            Spacer()
            control
        }
        .padding(10)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
        .contextMenu {
            Button(role: .destructive) { confirmDelete = item } label: { Label("Annuler et supprimer", systemImage: "trash") }
        }
    }

    private var statusText: String {
        switch item.state {
        case .failed: return item.errorMessage ?? "Échec"
        case .downloading:
            let pct = Int(item.progress * 100)
            let size = Format.bytes(item.bytesWritten)
            return size.isEmpty ? "\(pct) %" : "\(pct) % · \(size)"
        default: return item.state.label
        }
    }

    @ViewBuilder
    private var control: some View {
        switch item.state {
        case .downloading, .queued:
            Button { downloads.pause(item) } label: {
                ProgressRing(progress: item.progress) { Image(systemName: "pause.fill").font(.caption) }
            }
        case .paused:
            Button { downloads.resume(item) } label: {
                ProgressRing(progress: item.progress) { Image(systemName: "arrow.down").font(.caption.bold()) }
            }
        case .processing:
            ProgressView()
        case .failed:
            Button { downloads.resume(item) } label: {
                Image(systemName: "arrow.clockwise.circle.fill").font(.title)
            }
        case .completed:
            EmptyView()
        }
    }
}

struct ProgressRing<Inner: View>: View {
    let progress: Double
    @ViewBuilder var inner: () -> Inner

    var body: some View {
        ZStack {
            Circle().stroke(Color(white: 0.3), lineWidth: 3)
            Circle()
                .trim(from: 0, to: max(0.02, progress))
                .stroke(Theme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.3), value: progress)
            inner()
        }
        .frame(width: 34, height: 34)
        .foregroundStyle(.white)
    }
}
