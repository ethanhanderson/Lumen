import CryptoKit
import Foundation
import Synchronization

/// Decoded photos and compiled shape fields kept on disk between launches (I-REN-9).
///
/// A scene photo is a large progressive JPEG: its decode takes about 330 ms, and nothing makes that
/// decode faster without changing its pixels. So the decoded bytes are kept, keyed by the content of the
/// source file, the decode settings, and the system build. A hit returns exactly the bytes the decode
/// made. Copies of one photo in several scene folders share one entry.
enum MediaDiskCache {
    /// Raise this when `MediaByteCache.decodeImage` or the field compile changes its output.
    static let formatVersion = 1
    /// The oldest entries are deleted above this size.
    static let byteLimit = 3 * 1024 * 1024 * 1024

    private struct State {
        var disabled = ProcessInfo.processInfo.environment["LUMEN_NO_MEDIA_DISK_CACHE"] != nil
        var directory: URL = {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            return caches.appendingPathComponent("Lumen/Media", isDirectory: true)
        }()
        var hashes: [String: String] = [:]
        var writesSincePrune = -1
    }

    private static let state = Mutex(State())
    private static let writer = DispatchQueue(label: "LumenEngine.mediaDiskCache", qos: .utility)

    /// Tests point the cache at a temporary folder, or turn it off to measure a real decode.
    static func configure(directory: URL? = nil, disabled: Bool? = nil) {
        state.withLock {
            if let directory { $0.directory = directory }
            if let disabled { $0.disabled = disabled }
        }
    }

    /// The system build is part of every name: a system update can change what ImageIO or the GPU makes.
    private static let buildTag: String = {
        let text = ProcessInfo.processInfo.operatingSystemVersionString + "|v\(formatVersion)"
        return SHA256.hash(data: Data(text.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }()

    /// SHA-256 of the file's bytes. `stamp` (modification time and size) keys the memo, so a file is read once.
    static func contentHash(of url: URL, stamp: String) -> String? {
        let memoKey = url.path + "|" + stamp
        if let known = state.withLock({ $0.hashes[memoKey] }) { return known }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        state.withLock { $0.hashes[memoKey] = hash }
        return hash
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The entry name for one piece of decoded media. `settings` separates decodes of one file (`e2304`).
    static func name(contentHash: String, settings: String, kind: String) -> String {
        "\(contentHash)-\(settings)-\(buildTag).\(kind)"
    }

    /// An entry's payload after its 16-byte header (magic, width, height, reserved), or nil on a miss.
    /// - Ensures: the payload has exactly `width * height * bytesPerPixel` bytes.
    static func read(_ name: String, bytesPerPixel: Int) -> (width: Int, height: Int, payload: Data)? {
        let (disabled, directory) = state.withLock { ($0.disabled, $0.directory) }
        guard !disabled else { return nil }
        let url = directory.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count >= 16 else { return nil }
        let header = data.prefix(16).withUnsafeBytes { raw in
            (raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self), raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self),
             raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
        }
        let width = Int(header.1), height = Int(header.2)
        // The size limit keeps the product below from overflowing on a foreign file.
        guard header.0 == magic, (1...65536).contains(width), (1...65536).contains(height), data.count == 16 + width * height * bytesPerPixel else {
            return nil
        }
        // A hit is recent use: the prune deletes the entries with the oldest dates first.
        writer.async { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path) }
        return (width, height, data.dropFirst(16))
    }

    /// Store an entry in the background. A failed write only costs a later decode.
    static func write(_ name: String, width: Int, height: Int, payload: Data) {
        let (disabled, directory) = state.withLock { ($0.disabled, $0.directory) }
        guard !disabled else { return }
        writer.async {
            var data = Data(capacity: 16 + payload.count)
            for value in [magic, UInt32(width), UInt32(height), 0] {
                withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
            }
            data.append(payload)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: directory.appendingPathComponent(name), options: .atomic)
            let due = state.withLock { state -> Bool in
                state.writesSincePrune = (state.writesSincePrune + 1) % 32
                return state.writesSincePrune == 0
            }
            if due { prune(directory) }
        }
    }

    /// Block until queued writes are on disk (tests).
    static func flush() {
        writer.sync {}
    }

    private static let magic: UInt32 = 0x314D_434C // "LCM1"

    private static func prune(_ directory: URL) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        var entries = files.compactMap { url -> (url: URL, size: Int, date: Date)? in
            guard let values = try? url.resourceValues(forKeys: Set(keys)), let size = values.fileSize else { return nil }
            return (url, size, values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.size }
        guard total > byteLimit else { return }
        entries.sort { $0.date < $1.date }
        for entry in entries where total > byteLimit * 4 / 5 {
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
    }
}
