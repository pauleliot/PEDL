import Foundation

/// Fichiers vidéo "simples" (MP4/WebM/MOV) via une session URLSession d'arrière-plan.
final class ProgressiveDownloader: NSObject, URLSessionDownloadDelegate {
    static let identifier = "com.streamgrab.progressive"
    weak var sink: DownloadEventSink?

    lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    private var pausing = Set<String>()

    func start(id: UUID, url: URL, headers: [String: String], resumeData: Data?) {
        let task: URLSessionDownloadTask
        if let resumeData {
            task = session.downloadTask(withResumeData: resumeData)
        } else {
            var req = URLRequest(url: url)
            headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
            req.allowsCellularAccess = Prefs.allowsCellular
            task = session.downloadTask(with: req)
        }
        task.taskDescription = id.uuidString
        task.resume()
    }

    private func task(for id: UUID) async -> URLSessionDownloadTask? {
        let tasks = await session.allTasks
        return tasks.first { $0.taskDescription == id.uuidString } as? URLSessionDownloadTask
    }

    @MainActor
    func pause(id: UUID) async {
        guard let task = await task(for: id) else { return }
        pausing.insert(id.uuidString)
        let data = await task.cancelByProducingResumeData()
        sink?.downloadPausedWithResumeData(id: id, data: data)
    }

    func cancel(id: UUID) async {
        await task(for: id)?.cancel()
    }

    /// Identifiants des téléchargements encore vivants dans la session (après relance de l'app).
    func liveTaskIDs() async -> Set<UUID> {
        Set(await session.allTasks.compactMap { $0.taskDescription.flatMap(UUID.init(uuidString:)) })
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = downloadTask.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        let fraction = totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : 0
        MainActor.assumeIsolated {
            sink?.downloadProgress(id: id, fraction: fraction, written: totalBytesWritten, expected: totalBytesExpectedToWrite)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let err = URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
            MainActor.assumeIsolated { sink?.downloadFailed(id: id, error: err) }
            return
        }
        // Le fichier temporaire doit être déplacé avant la fin de cette méthode.
        var ext = downloadTask.originalRequest?.url?.pathExtension.lowercased() ?? ""
        if !["mp4", "m4v", "mov", "webm", "mkv", "ogv"].contains(ext) {
            let mime = downloadTask.response?.mimeType ?? ""
            ext = mime.contains("webm") ? "webm" : mime.contains("quicktime") ? "mov" : "mp4"
        }
        let dest = FilePaths.downloads.appendingPathComponent("\(id.uuidString).\(ext)")
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: location, to: dest)
            MainActor.assumeIsolated { sink?.downloadCompleted(id: id, url: dest) }
        } catch {
            MainActor.assumeIsolated { sink?.downloadFailed(id: id, error: error) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let desc = task.taskDescription, let id = UUID(uuidString: desc) else { return }
        if pausing.remove(desc) != nil { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        let resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        MainActor.assumeIsolated {
            if let resume { sink?.downloadPausedWithResumeData(id: id, data: resume) }
            sink?.downloadFailed(id: id, error: error)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        BackgroundSessionEvents.shared.complete(identifier: session.configuration.identifier)
    }
}
