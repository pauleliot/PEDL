import Foundation
import AVFoundation

/// Remultiplexage sans réencodage (passthrough) de plusieurs fichiers (1 vidéo + N audios)
/// en un MP4 unique. Les pistes audio sont placées dans un groupe alterné :
/// le lecteur n'en joue qu'une à la fois et propose le choix de la langue.
enum Remuxer {
    struct Input {
        let url: URL
        let isVideo: Bool
        let language: String?
        let title: String?
    }

    enum RemuxError: LocalizedError {
        case noTrack(String)
        case cannotAdd
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .noTrack(let f): return "Aucune piste lisible dans \(f)."
            case .cannotAdd: return "Piste incompatible avec le conteneur MP4."
            case .failed(let m): return "Assemblage impossible : \(m)"
            }
        }
    }

    private struct Pump: @unchecked Sendable {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let input: AVAssetWriterInput
    }

    static func remux(_ inputs: [Input], to destination: URL) async throws {
        try? FileManager.default.removeItem(at: destination)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        var pumps: [Pump] = []
        var audioInputs: [AVAssetWriterInput] = []

        for input in inputs {
            let asset = AVURLAsset(url: input.url)
            let type: AVMediaType = input.isVideo ? .video : .audio
            guard let track = try await asset.loadTracks(withMediaType: type).first else {
                throw RemuxError.noTrack(input.url.lastPathComponent)
            }
            let formats = try await track.load(.formatDescriptions)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw RemuxError.cannotAdd }
            reader.add(output)

            let writerInput = AVAssetWriterInput(mediaType: type, outputSettings: nil, sourceFormatHint: formats.first)
            writerInput.expectsMediaDataInRealTime = false
            if input.isVideo {
                writerInput.transform = try await track.load(.preferredTransform)
            }
            if let lang = input.language {
                writerInput.languageCode = iso639_2(lang)
                writerInput.extendedLanguageTag = lang
            }
            if let title = input.title {
                let item = AVMutableMetadataItem()
                item.identifier = .quickTimeUserDataTrackName
                item.value = title as NSString
                writerInput.metadata = [item]
            }
            guard writer.canAdd(writerInput) else { throw RemuxError.cannotAdd }
            writer.add(writerInput)
            pumps.append(Pump(reader: reader, output: output, input: writerInput))
            if !input.isVideo { audioInputs.append(writerInput) }
        }

        if audioInputs.count > 1 {
            let group = AVAssetWriterInputGroup(inputs: audioInputs, defaultInput: audioInputs[0])
            if writer.canAdd(group) { writer.add(group) }
        }

        guard writer.startWriting() else { throw RemuxError.failed(writer.error?.localizedDescription ?? "écriture") }
        writer.startSession(atSourceTime: .zero)
        for p in pumps {
            guard p.reader.startReading() else { throw RemuxError.failed(p.reader.error?.localizedDescription ?? "lecture") }
        }

        await withTaskGroup(of: Void.self) { group in
            for (i, p) in pumps.enumerated() {
                group.addTask { await pump(p, label: "remux.\(i)") }
            }
        }

        if let failed = pumps.first(where: { $0.reader.status == .failed }) {
            writer.cancelWriting()
            throw RemuxError.failed(failed.reader.error?.localizedDescription ?? "lecture")
        }
        await writer.finishWriting()
        if writer.status != .completed {
            throw RemuxError.failed(writer.error?.localizedDescription ?? "statut \(writer.status.rawValue)")
        }
    }

    private static func pump(_ p: Pump, label: String) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let queue = DispatchQueue(label: "com.streamgrab.\(label)")
            var finished = false
            p.input.requestMediaDataWhenReady(on: queue) {
                guard !finished else { return }
                while p.input.isReadyForMoreMediaData {
                    if let buffer = p.output.copyNextSampleBuffer() {
                        if !p.input.append(buffer) {
                            p.reader.cancelReading()
                            finished = true
                            p.input.markAsFinished()
                            cont.resume()
                            return
                        }
                    } else {
                        finished = true
                        p.input.markAsFinished()
                        cont.resume()
                        return
                    }
                }
            }
        }
    }

    /// Code ISO 639-2/T attendu par le conteneur MP4.
    static func iso639_2(_ code: String) -> String {
        let base = code.lowercased().split(separator: "-").first.map(String.init) ?? code.lowercased()
        if base.count == 3 { return base }
        let map = [
            "fr": "fra", "en": "eng", "es": "spa", "de": "deu", "it": "ita", "pt": "por", "nl": "nld", "ja": "jpn",
            "ko": "kor", "zh": "zho", "ru": "rus", "ar": "ara", "pl": "pol", "tr": "tur", "sv": "swe", "no": "nor",
            "nb": "nob", "da": "dan", "fi": "fin", "hi": "hin", "he": "heb", "el": "ell", "cs": "ces", "hu": "hun",
            "ro": "ron", "uk": "ukr", "vi": "vie", "th": "tha", "id": "ind", "ca": "cat"
        ]
        return map[base] ?? "und"
    }
}
