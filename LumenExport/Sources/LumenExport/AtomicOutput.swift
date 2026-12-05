import Foundation

/// Puts a finished temporary file at its destination in one step, so a reader never sees a half-written file.
enum AtomicOutput {
    /// - Ensures: on return, `destination` holds the complete file; on throw, `temporary` is removed and `destination`
    ///   is unchanged. See I3.
    static func place(_ temporary: URL, at destination: URL) throws {
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                // Atomic when the destination exists, and keeps its identity (an open file in Finder or QuickTime).
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: destination)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw ExportError.encode("cannot write \(destination.lastPathComponent): \(error.localizedDescription)")
        }
    }
}
