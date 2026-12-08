import Foundation
import SwiftData
import AVFoundation
import UIKit

/// Chef d'orchestre des téléchargements : crée les DownloadItem (SwiftData), délègue
/// au bon moteur (HLS / DASH / progressif), suit la progression et gère pause / reprise / suppression.
@MainActor
@Observable
final class DownloadManager {
    static let shared = DownloadManager()

    private let progressive = ProgressiveDownloader()
    private let dash = DASHDownloader()
    private let hls = HLSSegmentDownloader()
    /// Téléchargements segmentés (HLS, DASH) en cours dans l'app.
    private var segmentedTasks: [UUID: Task<Void, Never>] = [:]
    private var backgroundTasks: [UUID: UIBackgroundTaskIdentifier] = [:]
    private var lastSave = Date.distantPast

    /// Nombre de téléchargements actifs (badge de l'onglet).
    private(set) var activeCount = 0

    private var context: ModelContext { Persistence.container.mainContext }

    private init() {
        progressive.sink = self
    }

    // MARK: API

    func enqueue(_ request: DownloadRequest) {
        let item = DownloadItem(request: request)
        context.insert(item)
        save(force: true)
        Task {
            await fetchPoster(for: item, request: request)
            await start(item)
        }
    }

    func pause(_ item: DownloadItem) {
        guard item.state == .downloading || item.state == .queued else { return }
        item.state = .paused
        save(force: true)
        let id = item.id
        switch item.kind {
        case .progressive: Task { await progressive.pause(id: id) }
        case .hls, .dash: segmentedTasks[id]?.cancel(); segmentedTasks[id] = nil; endBackgroundTask(id)
        }
    }

    func resume(_ item: DownloadItem) {
        guard item.state == .paused || item.state == .failed else { return }
        Task { await start(item) }
    }

    func delete(_ item: DownloadItem) {
        let id = item.id
        switch item.kind {
        case .progressive: Task { await progressive.cancel(id: id) }
        case .hls: segmentedTasks[id]?.cancel(); segmentedTasks[id] = nil; HLSSegmentDownloader.cleanup(id: id)
        case .dash: segmentedTasks[id]?.cancel(); segmentedTasks[id] = nil; DASHDownloader.cleanup(id: id)
        }
        if let url = item.localURL { try? FileManager.default.removeItem(at: url) }
        if let thumb = item.thumbnailURL { try? FileManager.default.removeItem(at: thumb) }
        endBackgroundTask(id)
        context.delete(item)
        save(force: true)
    }

    func savePlaybackPosition(_ item: DownloadItem, seconds: Double) {
        item.playbackPosition = seconds
        save()
    }

    /// À appeler au lancement : rattache les tâches d'arrière-plan encore vivantes.
    func restore() {
        Task {
            let progLive = await progressive.liveTaskIDs()
            for item in fetchAll() where item.state == .downloading || item.state == .queued || item.state == .processing {
                switch item.kind {
                case .progressive where progLive.contains(item.id):
                    continue
                case .hls, .dash:
                    // Les segments déjà reçus sont conservés : la reprise repart du point d'arrêt.
                    item.state = .paused
                    item.errorMessage = "Interrompu — touchez Reprendre"
                default:
                    item.state = .failed
                    item.errorMessage = "Interrompu — touchez Réessayer"
                }
            }
            save(force: true)
        }
    }

    // MARK: moteurs

    private func start(_ item: DownloadItem) async {
        guard let request = item.request else {
            item.state = .failed
            item.errorMessage = "Requête de téléchargement illisible"
            save(force: true)
            return
        }
        item.state = .downloading
        item.errorMessage = nil
        save(force: true)
        let id = item.id
        let headers = await WebCookies.headers(for: request.streamURL, base: request.headers)

        switch request.kind {
        case .progressive:
            let url = request.video.url ?? request.streamURL
            let resume = item.resumeData
            item.resumeData = nil
            progressive.start(id: id, url: url, headers: headers, resumeData: resume)

        case .hls:
            let downloader = hls
            runSegmented(id: id) { progress, _ in
                try await downloader.run(id: id, request: request, headers: headers, progress: progress)
            }

        case .dash:
            let downloader = dash
            runSegmented(id: id) { progress, phase in
                try await downloader.run(id: id, request: request, headers: headers, progress: progress, phase: phase)
            }
        }
        refreshCount()
    }

    /// Lance un téléchargement segmenté dans une Task annulable (pause = annulation, reprise = relance).
    private func runSegmented(id: UUID,
                              work: @escaping (@escaping @Sendable (Double, Int64) -> Void,
                                               @escaping @Sendable (DownloadState) -> Void) async throws -> URL) {
        segmentedTasks[id]?.cancel()
        beginBackgroundTask(id)
        segmentedTasks[id] = Task { [weak self] in
            let progress: @Sendable (Double, Int64) -> Void = { fraction, bytes in
                Task { @MainActor in self?.downloadProgress(id: id, fraction: fraction, written: bytes, expected: 0) }
            }
            let phase: @Sendable (DownloadState) -> Void = { state in
                Task { @MainActor in self?.setState(id: id, state) }
            }
            do {
                let url = try await work(progress, phase)
                await MainActor.run { self?.downloadCompleted(id: id, url: url) }
            } catch is CancellationError {
                await MainActor.run { self?.endBackgroundTask(id) }
            } catch {
                await MainActor.run { self?.downloadFailed(id: id, error: error) }
            }
            await MainActor.run { self?.segmentedTasks[id] = nil }
        }
    }

    // MARK: utilitaires

    private func fetchAll() -> [DownloadItem] {
        (try? context.fetch(FetchDescriptor<DownloadItem>())) ?? []
    }

    private func item(_ id: UUID) -> DownloadItem? {
        var d = FetchDescriptor<DownloadItem>(predicate: #Predicate { $0.id == id })
        d.fetchLimit = 1
        return try? context.fetch(d).first
    }

    private func setState(id: UUID, _ state: DownloadState) {
        guard let item = item(id) else { return }
        item.state = state
        save(force: true)
    }

    private func save(force: Bool = false) {
        // Limite les écritures disque pendant les mises à jour de progression.
        if !force && Date().timeIntervalSince(lastSave) < 2 { return }
        lastSave = Date()
        try? context.save()
        refreshCount()
    }

    private func refreshCount() {
        activeCount = fetchAll().filter { $0.isActive }.count
    }

    private func beginBackgroundTask(_ id: UUID) {
        endBackgroundTask(id)
        backgroundTasks[id] = UIApplication.shared.beginBackgroundTask(withName: "dl-\(id.uuidString)") { [weak self] in
            // Temps écoulé : on met en pause proprement (les segments reçus sont sur disque).
            Task { @MainActor in
                guard let self, let item = self.item(id) else { return }
                self.pause(item)
                self.endBackgroundTask(id)
            }
        }
    }

    private func endBackgroundTask(_ id: UUID) {
        if let t = backgroundTasks.removeValue(forKey: id), t != .invalid {
            UIApplication.shared.endBackgroundTask(t)
        }
    }

    private func fetchPoster(for item: DownloadItem, request: DownloadRequest) async {
        guard let poster = request.posterURL else { return }
        var req = URLRequest(url: poster, timeoutInterval: 15)
        request.headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        guard let result = try? await URLSession.shared.data(for: req), UIImage(data: result.0) != nil else { return }
        let data = result.0
        let name = "\(item.id.uuidString).jpg"
        try? data.write(to: FilePaths.thumbnails.appendingPathComponent(name))
        item.thumbnailFile = name
        save(force: true)
    }

    private func generateThumbnail(for item: DownloadItem) async {
        // Les dossiers HLS ne sont pas lisibles par AVAssetImageGenerator : on garde l'affiche de la page.
        guard item.thumbnailFile == nil, let url = item.localURL, item.isPlayable, !item.isOfflineHLS else { return }
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 640, height: 360)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let at = CMTime(seconds: duration > 0 ? min(duration * 0.1, 60) : 1, preferredTimescale: 600)
        guard let generated = try? await gen.image(at: at),
              let jpeg = UIImage(cgImage: generated.image).jpegData(compressionQuality: 0.8) else { return }
        let name = "\(item.id.uuidString).jpg"
        try? jpeg.write(to: FilePaths.thumbnails.appendingPathComponent(name))
        item.thumbnailFile = name
        if item.durationSeconds <= 0, duration > 0 { item.durationSeconds = duration }
        save(force: true)
    }
}

extension DownloadManager: DownloadEventSink {
    func downloadProgress(id: UUID, fraction: Double, written: Int64, expected: Int64) {
        guard let item = item(id), item.state != .paused else { return }
        if item.state != .processing { item.state = .downloading }
        item.progress = fraction
        item.bytesWritten = written
        if expected > 0 { item.bytesExpected = expected }
        save()
    }

    func downloadLocation(id: UUID, url: URL) {
        guard let item = item(id) else { return }
        item.localRelativePath = FilePaths.relative(url)
        save(force: true)
    }

    func downloadCompleted(id: UUID, url: URL?) {
        endBackgroundTask(id)
        guard let item = item(id) else { return }
        if let url { item.localRelativePath = FilePaths.relative(url) }
        item.state = .completed
        item.progress = 1
        item.completedAt = Date()
        item.resumeData = nil
        if let local = item.localURL { item.sizeOnDisk = FilePaths.size(of: local) }
        save(force: true)
        Task { await generateThumbnail(for: item) }
    }

    func downloadFailed(id: UUID, error: Error) {
        endBackgroundTask(id)
        guard let item = item(id), item.state != .paused else { return }
        item.state = .failed
        // Domaine + code : indispensable pour diagnostiquer à distance.
        let ns = error as NSError
        item.errorMessage = "\(error.localizedDescription) [\(ns.domain) \(ns.code)]"
        save(force: true)
    }

    func downloadPausedWithResumeData(id: UUID, data: Data?) {
        guard let item = item(id) else { return }
        item.resumeData = data
        save(force: true)
    }
}
