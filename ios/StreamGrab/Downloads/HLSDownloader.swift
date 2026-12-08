import Foundation
import AVFoundation

/// HLS via AVAssetDownloadURLSession : produit un paquet .movpkg lisible hors ligne par AVPlayer,
/// avec les pistes audio / sous-titres choisies (sélection de langue native dans le lecteur).
/// Gère nativement le chiffrement AES-128 ; refuse naturellement la DRM FairPlay (non gérée ici).
final class HLSDownloader: NSObject, AVAssetDownloadDelegate {
    static let identifier = "com.streamgrab.hls"
    weak var sink: DownloadEventSink?

    lazy var session: AVAssetDownloadURLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        return AVAssetDownloadURLSession(configuration: config, assetDownloadDelegate: self, delegateQueue: .main)
    }()

    /// Progression par tâche puis par sélection média.
    private var progress: [Int: [AVMediaSelection: Double]] = [:]
    private var selectionCounts: [Int: Int] = [:]

    enum HLSDownloadError: LocalizedError {
        case cannotCreateTask
        var errorDescription: String? { "Impossible de créer la tâche de téléchargement HLS." }
    }

    @MainActor
    func start(id: UUID, request: DownloadRequest, headers: [String: String], cookies: [HTTPCookie], artwork: Data?) async throws {
        var options: [String: Any] = [
            "AVURLAssetHTTPHeaderFieldsKey": headers,
            AVURLAssetHTTPCookiesKey: cookies
        ]
        if !Prefs.allowsCellular { options[AVURLAssetAllowsCellularAccessKey] = false }
        let asset = AVURLAsset(url: request.streamURL, options: options)

        var selections: [AVMediaSelection] = []
        let preferred = try await asset.load(.preferredMediaSelection)
        if !request.audios.isEmpty, let group = try await asset.loadMediaSelectionGroup(for: .audible) {
            for audio in request.audios {
                guard let option = Self.match(audio.name, audio.language, in: group.options) else { continue }
                let sel = preferred.mutableCopy() as! AVMutableMediaSelection
                sel.select(option, in: group)
                selections.append(sel)
            }
        }
        if !request.subtitles.isEmpty, let group = try await asset.loadMediaSelectionGroup(for: .legible) {
            for sub in request.subtitles {
                guard let option = Self.match(sub.label, sub.language, in: group.options) else { continue }
                let sel = preferred.mutableCopy() as! AVMutableMediaSelection
                sel.select(option, in: group)
                selections.append(sel)
            }
        }
        if selections.isEmpty { selections = [preferred] }

        var taskOptions: [String: Any] = [:]
        if request.video.bandwidth > 0 {
            // AVFoundation choisit la plus petite variante dont le débit est >= à cette valeur.
            taskOptions[AVAssetDownloadTaskMinimumRequiredMediaBitrateKey] = request.video.bandwidth
        }
        guard let task = session.aggregateAssetDownloadTask(with: asset,
                                                           mediaSelections: selections,
                                                           assetTitle: request.title,
                                                           assetArtworkData: artwork,
                                                           options: taskOptions) else {
            throw HLSDownloadError.cannotCreateTask
        }
        task.taskDescription = id.uuidString
        selectionCounts[task.taskIdentifier] = selections.count
        task.resume()
    }

    static func match(_ name: String, _ language: String?, in options: [AVMediaSelectionOption]) -> AVMediaSelectionOption? {
        if let exact = options.first(where: { $0.displayName == name }) { return exact }
        guard let lang = language?.lowercased(), !lang.isEmpty else { return nil }
        let base = lang.split(separator: "-").first.map(String.init) ?? lang
        return options.first { opt in
            let tag = (opt.extendedLanguageTag ?? opt.locale?.identifier ?? "").lowercased()
            return tag == lang || tag.hasPrefix(base)
        }
    }

    private func task(for id: UUID) async -> URLSessionTask? {
        await session.allTasks.first { $0.taskDescription == id.uuidString }
    }

    func pause(id: UUID) async { await task(for: id)?.suspend() }
    func resume(id: UUID) async -> Bool {
        guard let t = await task(for: id) else { return false }
        t.resume()
        return true
    }
    func cancel(id: UUID) async { await task(for: id)?.cancel() }

    func liveTaskIDs() async -> Set<UUID> {
        Set(await session.allTasks.compactMap { $0.taskDescription.flatMap(UUID.init(uuidString:)) })
    }

    // MARK: AVAssetDownloadDelegate

    func urlSession(_ session: URLSession, aggregateAssetDownloadTask: AVAggregateAssetDownloadTask, willDownloadTo location: URL) {
        guard let id = aggregateAssetDownloadTask.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        MainActor.assumeIsolated { sink?.downloadLocation(id: id, url: location) }
    }

    func urlSession(_ session: URLSession, aggregateAssetDownloadTask: AVAggregateAssetDownloadTask,
                    didLoad timeRange: CMTimeRange, totalTimeRangesLoaded loadedTimeRanges: [NSValue],
                    timeRangeExpectedToLoad: CMTimeRange, for mediaSelection: AVMediaSelection) {
        guard let id = aggregateAssetDownloadTask.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        let expected = timeRangeExpectedToLoad.duration.seconds
        guard expected > 0 else { return }
        let loaded = loadedTimeRanges.reduce(0.0) { $0 + $1.timeRangeValue.duration.seconds }
        let key = aggregateAssetDownloadTask.taskIdentifier
        progress[key, default: [:]][mediaSelection] = min(1, loaded / expected)
        let parts = progress[key] ?? [:]
        let count = max(selectionCounts[key] ?? parts.count, parts.count, 1)
        let overall = parts.values.reduce(0, +) / Double(count)
        let written = aggregateAssetDownloadTask.countOfBytesReceived
        MainActor.assumeIsolated { sink?.downloadProgress(id: id, fraction: overall, written: written, expected: 0) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        progress[task.taskIdentifier] = nil
        selectionCounts[task.taskIdentifier] = nil
        MainActor.assumeIsolated {
            if let error {
                if (error as NSError).code == NSURLErrorCancelled { return }
                sink?.downloadFailed(id: id, error: error)
            } else {
                sink?.downloadCompleted(id: id, url: nil)
            }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        BackgroundSessionEvents.shared.complete(identifier: session.configuration.identifier)
    }
}
