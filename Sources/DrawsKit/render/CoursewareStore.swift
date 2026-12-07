import Foundation
import CryptoKit

struct StepAssets {
    let original: String?
    let previewHash: String?
    let previewURL: URL?

    init?(_ url: URL) {
        guard url.deletingLastPathComponent().lastPathComponent == "slides",
              url.pathExtension == "svg" else { return nil }
        var parts = url.deletingPathExtension().lastPathComponent.split(separator: "-")[...]
        guard parts.popFirst() == "cw1" else { return nil }
        let external = parts.first == "external"
        if external { parts.removeFirst() }
        guard (1...2).contains(parts.count), parts.allSatisfy({ part in
            part.utf8.count == 64 && part.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }), let hash = parts.popFirst() else { return nil }
        original = external ? nil : String(hash)
        previewHash = parts.first.map(String.init)
        previewURL = previewHash.flatMap { URL(string: "../previews/" + $0 + ".webp", relativeTo: url)?.absoluteURL }
    }
}

struct CoursewareStore {
    private final class Download {
        let done = DispatchGroup()
        var result: Result<Data, Error>?
        init() { done.enter() }
    }
    private static let lock = NSLock()
    private static let writer = DispatchQueue(label: "io.drawskit.courseware-store", qos: .utility)
    private static var pending: [URL: Data] = [:]
    private static var downloads: [URL: Download] = [:]
    private let directory: URL
    init(root: URL, app: String, user: String) {
        let scope = Self.digest(Data((app + "\0" + user).utf8))
        directory = root.appendingPathComponent("courseware").appendingPathComponent(scope)
    }
    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    func read(_ hash: String?, source: (String) -> Void = { _ in }) -> Data? {
        guard let hash else { return nil }
        let file = directory.appendingPathComponent(hash)
        Self.lock.lock()
        let queued = Self.pending[file]
        Self.lock.unlock()
        if let queued { source("memory"); return queued }
        guard let data = try? Data(contentsOf: file), Self.digest(data) == hash else { return nil }
        source("disk")
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return data
    }
    func load(_ hash: String, source: (String) -> Void = { _ in }, download: () throws -> Data) throws -> Data {
        let file = directory.appendingPathComponent(hash)
        Self.lock.lock()
        if let running = Self.downloads[file] {
            Self.lock.unlock()
            source("inflight")
            running.done.wait()
            guard let result = running.result else { throw CocoaError(.fileReadUnknown) }
            return try result.get()
        }
        let running = Download()
        Self.downloads[file] = running
        Self.lock.unlock()
        let result = Result { try read(hash, source: source) ?? verified(hash, download()) }
        Self.lock.lock()
        running.result = result
        Self.downloads.removeValue(forKey: file)
        Self.lock.unlock()
        running.done.leave()
        return try result.get()
    }

    private func verified(_ hash: String, _ bytes: Data) throws -> Data {
        guard Self.digest(bytes) == hash else { throw CocoaError(.fileReadCorruptFile) }
        let file = directory.appendingPathComponent(hash)
        Self.lock.lock()
        guard bytes.count <= 128 * 1024 * 1024, Self.pending.count < 8, Self.pending[file] == nil else {
            Self.lock.unlock()
            return bytes
        }
        Self.pending[file] = bytes
        Self.lock.unlock()
        Self.writer.async {
            persist(file, bytes)
            Self.lock.lock()
            Self.pending.removeValue(forKey: file)
            Self.lock.unlock()
        }
        return bytes
    }

    private func persist(_ file: URL, _ bytes: Data) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try bytes.write(to: file, options: .atomic)
            let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
            let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            let entries = files.compactMap { url -> (URL, Int, Date)? in
                guard let v = try? url.resourceValues(forKeys: keys) else { return nil }
                return (url, v.fileSize ?? 0, v.contentModificationDate ?? .distantPast)
            }
            var size = 0
            for (url, count, _) in entries.sorted(by: { $0.2 > $1.2 }) {
                size += count
                if size > 128 * 1024 * 1024 { try? fm.removeItem(at: url) }
            }
        } catch { /* Storage pressure must not prevent drawing verified bytes. */ }
    }
}
