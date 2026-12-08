import Foundation
import SwiftData

enum DownloadState: String, Codable {
    case queued, downloading, paused, processing, completed, failed

    var label: String {
        switch self {
        case .queued: return "En attente"
        case .downloading: return "Téléchargement"
        case .paused: return "En pause"
        case .processing: return "Assemblage…"
        case .completed: return "Terminé"
        case .failed: return "Échec"
        }
    }
}

@Model
final class DownloadItem {
    @Attribute(.unique) var id: UUID
    var title: String
    var kindRaw: String
    var stateRaw: String
    var streamURL: String
    var pageURL: String?
    var posterURL: String?
    var qualityLabel: String
    var audioLabels: [String]
    var progress: Double
    var bytesWritten: Int64
    var bytesExpected: Int64
    var sizeOnDisk: Int64
    var durationSeconds: Double
    var playbackPosition: Double
    /// Chemin relatif au dossier personnel de l'app (NSHomeDirectory) : stable entre les réinstallations/màj.
    var localRelativePath: String?
    var thumbnailFile: String?
    var errorMessage: String?
    var resumeData: Data?
    var requestData: Data?
    var createdAt: Date
    var completedAt: Date?

    init(request: DownloadRequest) {
        id = UUID()
        title = request.title
        kindRaw = request.kind.rawValue
        stateRaw = DownloadState.queued.rawValue
        streamURL = request.streamURL.absoluteString
        pageURL = request.pageURL?.absoluteString
        posterURL = request.posterURL?.absoluteString
        qualityLabel = request.video.label
        audioLabels = request.audios.map(\.label)
        progress = 0
        bytesWritten = 0
        bytesExpected = request.video.estimatedBytes ?? 0
        sizeOnDisk = 0
        durationSeconds = request.duration
        playbackPosition = 0
        requestData = try? JSONEncoder().encode(request)
        createdAt = Date()
    }

    var kind: StreamKind { StreamKind(rawValue: kindRaw) ?? .progressive }

    var state: DownloadState {
        get { DownloadState(rawValue: stateRaw) ?? .failed }
        set { stateRaw = newValue.rawValue }
    }

    var request: DownloadRequest? {
        requestData.flatMap { try? JSONDecoder().decode(DownloadRequest.self, from: $0) }
    }

    var localURL: URL? {
        localRelativePath.map { FilePaths.home.appendingPathComponent($0) }
    }

    var thumbnailURL: URL? {
        thumbnailFile.map { FilePaths.thumbnails.appendingPathComponent($0) }
    }

    var isActive: Bool { [.queued, .downloading, .paused, .processing].contains(state) }

    /// Dossier HLS hors ligne (lu via LocalHLSServer).
    var isOfflineHLS: Bool { localURL?.pathExtension.lowercased() == "sgoffline" }

    /// Le lecteur intégré sait-il lire ce fichier ?
    var isPlayable: Bool {
        guard state == .completed, let url = localURL else { return false }
        return !["webm", "mkv", "ts"].contains(url.pathExtension.lowercased())
    }

    /// Fichier exportable (partage / Fichiers) : pas les paquets HLS.
    var isExportable: Bool {
        guard state == .completed, let url = localURL else { return false }
        return !["movpkg", "sgoffline"].contains(url.pathExtension.lowercased())
    }
}

enum Persistence {
    static let container: ModelContainer = {
        do {
            return try ModelContainer(for: DownloadItem.self)
        } catch {
            fatalError("Impossible d'ouvrir la base SwiftData : \(error)")
        }
    }()
}

enum FilePaths {
    static let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)

    /// Documents/StreamGrab : visible dans l'app Fichiers (UIFileSharingEnabled).
    static var downloads: URL {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("StreamGrab", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var work: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Work", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var thumbnails: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func relative(_ url: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let homePath = home.standardizedFileURL.resolvingSymlinksInPath().path
        if path.hasPrefix(homePath) {
            return String(path.dropFirst(homePath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        return url.relativePath
    }

    static func safeFileName(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.newlines).union(.controlCharacters)
        let cleaned = s.components(separatedBy: bad).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String((cleaned.isEmpty ? "video" : cleaned).prefix(100))
    }

    /// Taille d'un fichier ou d'un dossier (.movpkg).
    static func size(of url: URL) -> Int64 {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        var total: Int64 = 0
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
        while let f = e?.nextObject() as? URL {
            total += Int64((try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return total
    }

    static var freeSpace: Int64 {
        let v = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage ?? 0
    }
}
