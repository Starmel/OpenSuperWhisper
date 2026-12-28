import Foundation
import CryptoKit

struct TinyAsset: Decodable, Identifiable {
    let id: String
    let bytes: Int64
    let unpacked: Int64
    let sha256: String
    let languages: [String]

    var url: URL {
        URL(string: "https://raw.githubusercontent.com/dkaraush/tinyasr/\(TinyCatalog.revision)/models/\(id).gz")!
    }

    func exists(in directory: URL) -> Bool {
        let path = directory.appendingPathComponent(id).path
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        return attrs?[.size] as? Int64 == unpacked
    }
}

enum TinyCatalog {
    static let revision = "39021c5372df3d311c9968583c60331e03ab097b"
    static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("OpenSuperWhisper/TinyASR/\(revision.prefix(7))", isDirectory: true)
    static let assets: [TinyAsset] = {
        guard let url = Bundle(for: TinyASREngine.self).url(forResource: "tinyasr-models", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([TinyAsset].self, from: data) else { return [] }
        return entries
    }()
    static let shared = assets.filter { $0.languages.isEmpty }
    static let packs = assets.filter { !$0.languages.isEmpty }

    static func installed(in directory: URL = directory) -> [TinyAsset] {
        guard shared.allSatisfy({ $0.exists(in: directory) }) else { return [] }
        return packs.filter { $0.exists(in: directory) }
    }

    // A language can occur in several models. Reuse an installed pack before
    // suggesting the preferred one from the manifest.
    static func pack(for code: String, installed: [TinyAsset]) -> TinyAsset? {
        installed.first { $0.languages.contains(code) } ?? packs.first { $0.languages.contains(code) }
    }

    static func languages(_ packs: [TinyAsset]) -> [String] {
        ["auto"] + Set(packs.flatMap(\.languages)).sorted { name($0) < name($1) }
    }

    static func name(_ code: String) -> String {
        if let name = LanguageUtil.languageNames[code] { return name }
        let parts = code.split(whereSeparator: { $0 == "-" || $0 == "_" })
        guard let first = parts.first else { return code }
        let language = Locale(identifier: "en").localizedString(forLanguageCode: String(first)) ?? String(first)
        guard parts.count > 1 else { return language }
        let variant = parts.dropFirst().joined(separator: "-")
        let label = ["Latn": "Latin", "latn": "Latin", "Cyrl": "Cyrillic", "Hans": "Simplified",
                     "Hant": "Traditional", "Hira": "Hiragana", "Kana": "Katakana", "Deva": "Devanagari"]
        return "\(language) (\(label[variant] ?? variant))"
    }
}

struct TinyFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private final class TinyDownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let update: @Sendable (Int64) -> Void
    init(_ update: @escaping @Sendable (Int64) -> Void) { self.update = update }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) { update(totalBytesWritten) }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
}

enum TinyInstaller {
    static func install(_ pack: TinyAsset, in directory: URL = TinyCatalog.directory,
                        progress: @escaping @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let missing = (TinyCatalog.shared + [pack]).filter { !$0.exists(in: directory) }
        let total = missing.reduce(Int64(0)) { $0 + $1.bytes }
        let required = missing.reduce(total) { $0 + $1.unpacked }
        let space = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = space.volumeAvailableCapacityForImportantUsage, free < required {
            throw TinyFailure("Insufficient disk space. Free up \(ByteCountFormatter.string(fromByteCount: required, countStyle: .file)) and try again.")
        }
        var done: Int64 = 0
        for item in missing {
            try Task.checkCancellation()
            let delegate = TinyDownloadProgress { [done] bytes in
                progress(Double(done + bytes) / Double(total))
            }
            let (archive, response) = try await URLSession.shared.download(for: URLRequest(url: item.url), delegate: delegate)
            defer { try? fm.removeItem(at: archive) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw TinyFailure("Could not download \(item.id). Please retry.")
            }
            try unpack(item, archive: archive, directory: directory)
            done += item.bytes
        }
    }

    static func unpack(_ item: TinyAsset, archive: URL, directory: URL) throws {
        try Task.checkCancellation()
        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        guard data.count == item.bytes,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == item.sha256 else {
            throw TinyFailure("The download for \(item.id) is damaged. Please retry.")
        }
        let fm = FileManager.default
        let temporary = directory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: temporary) }
        guard fm.createFile(atPath: temporary.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: temporary)
        defer { try? output.close() }
        let gzip = Process()
        gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gzip.arguments = ["-dc"]
        let input = try FileHandle(forReadingFrom: archive)
        defer { try? input.close() }
        gzip.standardInput = input
        gzip.standardOutput = output
        try gzip.run()
        gzip.waitUntilExit()
        try Task.checkCancellation()
        let size = try output.seekToEnd()
        guard gzip.terminationStatus == 0, size == item.unpacked else {
            throw TinyFailure("Failed to unpack \(item.id). Please retry.")
        }
        let target = directory.appendingPathComponent(item.id)
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: target)
        }
    }
}
