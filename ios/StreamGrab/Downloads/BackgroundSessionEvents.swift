import Foundation

/// Conserve les completion handlers fournis par iOS quand l'app est relancée
/// en arrière-plan pour traiter les événements d'une session URLSession background.
final class BackgroundSessionEvents {
    static let shared = BackgroundSessionEvents()
    private var handlers: [String: () -> Void] = [:]
    private let lock = NSLock()

    func store(identifier: String, handler: @escaping () -> Void) {
        lock.lock(); handlers[identifier] = handler; lock.unlock()
    }

    func complete(identifier: String?) {
        guard let identifier else { return }
        lock.lock()
        let h = handlers.removeValue(forKey: identifier)
        lock.unlock()
        DispatchQueue.main.async { h?() }
    }
}

/// Événements remontés par les moteurs de téléchargement (toujours sur le main thread).
@MainActor
protocol DownloadEventSink: AnyObject {
    func downloadProgress(id: UUID, fraction: Double, written: Int64, expected: Int64)
    func downloadLocation(id: UUID, url: URL)
    func downloadCompleted(id: UUID, url: URL?)
    func downloadFailed(id: UUID, error: Error)
    func downloadPausedWithResumeData(id: UUID, data: Data?)
}
