import Foundation

/// Why an export did not produce a file. Every case carries the reason in plain words.
public enum ExportError: Error, Equatable, CustomStringConvertible, Sendable {
    case options(String)
    case scene(String)
    case notALoop(String)
    case render(String)
    case encode(String)
    case cancelled

    /// Process exit code for the CLIs: 1 options or scene, 2 render, 3 encode or cancelled, 4 not a loop.
    public var exitCode: Int32 {
        switch self {
        case .options, .scene: 1
        case .render: 2
        case .encode, .cancelled: 3
        case .notALoop: 4
        }
    }

    public var description: String {
        switch self {
        case .options(let reason): "Export options: \(reason)"
        case .scene(let reason): "Scene: \(reason)"
        case .notALoop(let reason): "Not a loop: \(reason)"
        case .render(let reason): "Render: \(reason)"
        case .encode(let reason): "Encode: \(reason)"
        case .cancelled: "The export was cancelled."
        }
    }
}

/// Runs file or encoder work and reports any failure as `ExportError.encode`, so every export throws only
/// `ExportError` (the CLIs map it to an exit code). `ExportError` and `CancellationError` pass through.
func asEncodeError<T>(_ body: () throws -> T) throws -> T {
    do { return try body() } catch let error as ExportError { throw error } catch let error as CancellationError { throw error }
    catch { throw ExportError.encode(error.localizedDescription) }
}

/// The async form of `asEncodeError(_:)`.
func asEncodeError<T>(_ body: () async throws -> T) async throws -> T {
    do { return try await body() } catch let error as ExportError { throw error } catch let error as CancellationError { throw error }
    catch { throw ExportError.encode(error.localizedDescription) }
}
