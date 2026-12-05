import Foundation
import Synchronization

/// The cross-process writer lock (I-APP-DB-2): `flock(fd, LOCK_EX | LOCK_NB)` on `<store dir>/writer.lock`.
/// The lock dies with the process, so a crash never leaves a stale lock.
public final class StoreLock: Sendable {
    /// The pid of the holder at the time of `acquire`.
    public let pid: Int32

    /// The file descriptor that holds the `flock`; nil after `release()`.
    private let descriptor: Mutex<Int32?>

    private init(pid: Int32, descriptor: Int32) {
        self.pid = pid
        self.descriptor = Mutex(descriptor)
    }

    /// The bytes of the pid line: ten digits and a newline, so every pid has the same width.
    static let pidLineWidth = 11

    /// Takes the lock and writes this process id into the file as one fixed-width line (see `pidLine`).
    /// - Requires: the directory of `url` exists or can be created.
    /// - Ensures: the lock is held until `release()` or the end of the process.
    /// - Throws: `StoreError.locked(pid:)` when another open file description holds it; `pid` is read from the file, up to 3
    ///   times 10 ms apart (the holder may be between its `ftruncate` and its `pwrite`), 0 if unreadable.
    ///   `StoreError.io` when the file cannot be opened.
    public static func acquire(at url: URL) throws -> StoreLock {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw StoreError.io("Cannot create \(directory.path): \(error.localizedDescription)")
        }
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            throw StoreError.io("Cannot open \(url.path): \(String(cString: strerror(errno)))")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let reason = errno
            let holder = reason == EWOULDBLOCK ? readHolder(descriptor) : 0
            close(descriptor)
            if reason == EWOULDBLOCK { throw StoreError.locked(pid: holder) }
            throw StoreError.io("Cannot lock \(url.path): \(String(cString: strerror(reason)))")
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        writePID(pid, to: descriptor)
        return StoreLock(pid: pid, descriptor: descriptor)
    }

    /// Ensures: another `acquire` on the same file can succeed. Calling it twice is safe.
    public func release() {
        descriptor.withLock { held in
            guard let value = held else { return }
            flock(value, LOCK_UN)
            close(value)
            held = nil
        }
    }

    /// The lock ends with the object, so a dropped database never holds the file.
    deinit {
        release()
    }

    /// The pid of the holder: 0 when the file has none after 3 reads, 10 ms apart.
    private static func readHolder(_ descriptor: Int32) -> Int32 {
        for attempt in 0..<3 {
            if attempt > 0 { usleep(10_000) }
            let pid = readPID(descriptor)
            if pid > 0 { return pid }
        }
        return 0
    }

    /// Reads the pid that the holder wrote; 0 when the file has none.
    private static func readPID(_ descriptor: Int32) -> Int32 {
        var buffer = [UInt8](repeating: 0, count: 32)
        let count = pread(descriptor, &buffer, buffer.count, 0)
        guard count > 0, let text = String(bytes: buffer.prefix(count), encoding: .utf8) else { return 0 }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// `pid` as ten zero-padded digits and a newline.
    static func pidLine(_ pid: Int32) -> [UInt8] {
        let digits = String(max(pid, 0))
        return Array((String(repeating: "0", count: max(pidLineWidth - 1 - digits.count, 0)) + digits + "\n").utf8)
    }

    /// Empties the file, then writes the whole line with one `pwrite`.
    private static func writePID(_ pid: Int32, to descriptor: Int32) {
        ftruncate(descriptor, 0)
        let bytes = pidLine(pid)
        pwrite(descriptor, bytes, bytes.count, 0)
    }
}
