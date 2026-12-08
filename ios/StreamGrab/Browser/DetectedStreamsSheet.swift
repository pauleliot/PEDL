import SwiftUI

/// Liste des flux détectés dans l'onglet ; chaque flux ouvre l'écran de choix qualité / audio.
struct DetectedStreamsSheet: View {
    @ObservedObject var tab: BrowserTab
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if tab.streams.isEmpty {
                    ContentUnavailableView("Aucun flux détecté",
                                           systemImage: "film",
                                           description: Text("Lancez la lecture de la vidéo pour que ses flux soient repérés."))
                }
                ForEach(tab.streams.sorted { rank($0) < rank($1) }) { stream in
                    NavigationLink {
                        StreamOptionsView(stream: stream) { dismiss() }
                    } label: {
                        StreamRow(stream: stream)
                    }
                }
            }
            .navigationTitle("Vidéos de la page")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Fermer") { dismiss() } } }
        }
    }

    private func rank(_ s: DetectedStream) -> Int {
        switch s.kind { case .hls: return 0; case .dash: return 1; case .progressive: return 2 }
    }
}

struct KindBadge: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.25), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(color)
    }

    static func color(for kind: StreamKind) -> Color {
        switch kind { case .hls: return .blue; case .dash: return .purple; case .progressive: return .green }
    }
}

private struct StreamRow: View {
    let stream: DetectedStream
    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: stream.posterURL) { img in
                img.resizable().scaledToFill()
            } placeholder: {
                Image(systemName: "play.rectangle").foregroundStyle(.secondary)
            }
            .frame(width: 72, height: 42)
            .background(Color(white: 0.15))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 4) {
                Text(stream.title).font(.subheadline).lineLimit(2)
                HStack(spacing: 6) {
                    KindBadge(text: stream.kind.label, color: KindBadge.color(for: stream.kind))
                    Text(stream.host).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }
}

/// Analyse du flux + choix qualité, pistes audio et sous-titres, puis lancement du téléchargement.
struct StreamOptionsView: View {
    let stream: DetectedStream
    var onQueued: () -> Void

    @Environment(DownloadManager.self) private var downloads
    @AppStorage(Prefs.preferredMaxHeight) private var preferredMaxHeight = 0
    @AppStorage(Prefs.preferredAudioLanguage) private var preferredLanguage = "fr"

    @State private var info: StreamInfo?
    @State private var videoID: String = ""
    @State private var audioIDs: Set<String> = []
    @State private var subtitleIDs: Set<String> = []
    @State private var title: String = ""
    @State private var queued = false

    var body: some View {
        Form {
            if let info {
                Section {
                    TextField("Titre", text: $title)
                    LabeledContent("Type") { KindBadge(text: stream.kind.label, color: KindBadge.color(for: stream.kind)) }
                    if info.duration > 0 { LabeledContent("Durée", value: Format.duration(info.duration)) }
                    LabeledContent("Source", value: stream.host)
                }
                if info.isDRM {
                    warning("Contenu protégé par DRM", "Ce flux est chiffré par un système de gestion des droits : il ne peut pas être téléchargé.", "lock.fill")
                } else if info.isLive {
                    warning("Direct", "Les flux en direct ne sont pas pris en charge.", "dot.radiowaves.left.and.right")
                } else if let reason = info.unsupportedReason {
                    warning("Indisponible", reason, "exclamationmark.triangle")
                } else {
                    Section("Qualité") {
                        Picker("Qualité", selection: $videoID) {
                            ForEach(info.videos) { v in
                                Text(v.label + (v.estimatedBytes.map { " · ~" + Format.bytes($0) } ?? "")).tag(v.id)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                    if !info.audios.isEmpty {
                        Section("Pistes audio") {
                            ForEach(info.audios) { a in toggleRow(a.label, id: a.id, set: $audioIDs) }
                        }
                    }
                    if !info.subtitles.isEmpty && stream.kind == .hls {
                        Section("Sous-titres") {
                            ForEach(info.subtitles) { s in toggleRow(s.label, id: s.id, set: $subtitleIDs) }
                        }
                    }
                    if stream.kind == .progressive, ["webm", "mkv"].contains(stream.url.pathExtension.lowercased()) {
                        Section { Text("Format \(stream.url.pathExtension.uppercased()) : téléchargeable mais non lisible par le lecteur intégré (exportez-le vers Fichiers / VLC).").font(.footnote).foregroundStyle(.secondary) }
                    }
                    Section {
                        Button {
                            enqueue(info)
                        } label: {
                            Label(queued ? "Ajouté aux téléchargements" : "Télécharger", systemImage: queued ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                                .frame(maxWidth: .infinity)
                                .fontWeight(.semibold)
                        }
                        .disabled(queued || videoID.isEmpty || (!info.audios.isEmpty && audioIDs.isEmpty))
                    }
                }
            } else {
                Section {
                    HStack { ProgressView(); Text("Analyse du flux…").foregroundStyle(.secondary) }
                }
            }
            Section("URL du flux") {
                Text(stream.url.absoluteString).font(.caption.monospaced()).textSelection(.enabled).lineLimit(4)
                Button("Copier l'URL") { UIPasteboard.general.string = stream.url.absoluteString }
            }
        }
        .navigationTitle("Télécharger")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            title = stream.title
            let result = await StreamAnalyzer.analyze(stream)
            applyDefaults(result)
            info = result
        }
    }

    private func warning(_ title: String, _ message: String, _ icon: String) -> some View {
        Section {
            Label { VStack(alignment: .leading) { Text(title).bold(); Text(message).font(.footnote).foregroundStyle(.secondary) } }
                icon: { Image(systemName: icon).foregroundStyle(.orange) }
        }
    }

    private func toggleRow(_ label: String, id: String, set: Binding<Set<String>>) -> some View {
        Toggle(label, isOn: Binding(
            get: { set.wrappedValue.contains(id) },
            set: { on in if on { set.wrappedValue.insert(id) } else { set.wrappedValue.remove(id) } }))
    }

    private func applyDefaults(_ info: StreamInfo) {
        let videos = info.videos
        if preferredMaxHeight > 0, let v = videos.first(where: { ($0.height ?? 0) > 0 && ($0.height ?? 0) <= preferredMaxHeight }) {
            videoID = v.id
        } else {
            videoID = videos.first?.id ?? ""
        }
        let lang = preferredLanguage.lowercased()
        if let a = info.audios.first(where: { ($0.language ?? "").lowercased().hasPrefix(lang) }) {
            audioIDs = [a.id]
        } else if let a = info.audios.first(where: \.isDefault) ?? info.audios.first {
            audioIDs = [a.id]
        }
    }

    private func enqueue(_ info: StreamInfo) {
        guard let video = info.videos.first(where: { $0.id == videoID }) else { return }
        let request = DownloadRequest(
            title: title.isEmpty ? stream.title : title,
            kind: stream.kind,
            streamURL: stream.url,
            pageURL: stream.pageURL,
            posterURL: stream.posterURL,
            userAgent: stream.userAgent,
            duration: info.duration,
            video: video,
            audios: info.audios.filter { audioIDs.contains($0.id) },
            subtitles: info.subtitles.filter { subtitleIDs.contains($0.id) })
        downloads.enqueue(request)
        queued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { onQueued() }
    }
}
