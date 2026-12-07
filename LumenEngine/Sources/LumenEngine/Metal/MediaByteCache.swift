import Accelerate
import CoreGraphics
import Foundation
import ImageIO

/// Decoded photos and SVG fields shared by every renderer in the process.
/// A frame must not decode the same file again.
final class MediaByteCache: @unchecked Sendable {
    static let shared = MediaByteCache()

    final class ImageBytes {
        let width: Int
        let height: Int
        let rgba: [UInt8]

        init(width: Int, height: Int, rgba: [UInt8]) {
            self.width = width
            self.height = height
            self.rgba = rgba
        }

        var byteCount: Int { rgba.count }
    }

    final class FieldBytes {
        let width: Int
        let height: Int
        let values: [Float]

        init(width: Int, height: Int, values: [Float]) {
            self.width = width
            self.height = height
            self.values = values
        }
    }

    /// The outline and grid of an `.svg` Glass shape (I-VEC-LIVE), by SVG content hash. Device free: the buffers are
    /// made per device from it (`MetalContext.vectorShapes`).
    final class VectorGeometry: Sendable {
        let contentHash: String
        let outline: VectorOutline
        let grid: OutlineGrid

        init(contentHash: String, outline: VectorOutline, grid: OutlineGrid) {
            self.contentHash = contentHash
            self.outline = outline
            self.grid = grid
        }
    }

    private let lock = NSLock()
    private var vectors: [String: VectorGeometry] = [:]
    private var vectorOrder: [String] = []
    private var contentVectors: [String: VectorGeometry] = [:]
    private var images: [String: ImageBytes] = [:]
    private var imageOrder: [String] = []
    private var imageBytes = 0
    private var fields: [String: FieldBytes] = [:]
    private var fieldOrder: [String] = []
    private var owners: Set<String> = []
    private var waiters: [String: [DispatchSemaphore]] = [:]
    private var failed: Set<String> = []
    /// How many path keys hold each decoded photo, so a shared photo counts its bytes once.
    private var imageHolders: [ObjectIdentifier: Int] = [:]
    /// Decoded photos by file content and decode size. Copies of one photo in several scene folders share
    /// one decode. Weak: `images` owns the bytes and its limit decides how long they live.
    private var contentImages: [String: WeakImage] = [:]
    private var contentOwners: Set<String> = []
    /// Content keys whose decode failed, so the callers that waited do not each decode the bad file again.
    private var failedContent: Set<String> = []

    private struct WeakImage {
        weak var value: ImageBytes?
    }

    enum Fetch<Value> {
        case ready(Value)
        case pending
        case missing
    }
    private let imageLimit = 384 * 1024 * 1024

    func imageKey(urlString: String, maxEdge: Int) -> String? {
        guard let file = Self.file(urlString) else { return nil }
        return "image|\(file.path)|\(file.stamp)|\(maxEdge)"
    }

    func fieldKey(urlString: String) -> String? {
        guard let file = Self.file(urlString) else { return nil }
        return "sdf|\(file.path)|\(file.stamp)"
    }

    /// The key of an `.svg` shape: file path and stamp, so a file edit is a new key.
    func vectorKey(urlString: String) -> String? {
        guard let file = Self.file(urlString) else { return nil }
        return "vec|\(file.path)|\(file.stamp)"
    }

    func preloadVector(urlString: String) {
        _ = fetchVector(urlString: urlString, wait: true)
    }

    /// True when the decoded field of this key (`fieldKey`) is in memory (tests: an `.svg` Glass source decodes none).
    func hasField(key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return fields[key] != nil
    }

    /// True when the geometry of this key is in memory.
    func hasVector(key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return vectors[key] != nil
    }

    func isFailedVector(urlString: String) -> Bool {
        guard let key = vectorKey(urlString: urlString) else { return true }
        return isFailed(key)
    }

    /// The outline and grid of an `.svg` shape. Same wait and pending rules as `fetchField`.
    /// - Ensures: two paths with the same SVG bytes share one geometry; nothing is written to disk (I-VEC-LIVE).
    func fetchVector(urlString: String, wait: Bool) -> Fetch<VectorGeometry> {
        guard let key = vectorKey(urlString: urlString) else { return .missing }
        if let cached = cachedVector(key) { return .ready(cached) }
        if isFailed(key) { return .missing }
        let started = start(key)
        let build: @Sendable () -> Void = {
            self.storeVector(key, Self.resolve(urlString).flatMap { self.buildVector(at: $0) })
        }
        if started {
            if wait {
                build()
            } else {
                DispatchQueue.global(qos: .userInitiated).async(execute: build)
                return .pending
            }
        } else if isFailed(key) {
            return .missing
        } else if let cached = cachedVector(key) {
            return .ready(cached)
        } else if wait {
            waitFor(key)
        } else {
            return .pending
        }
        if let cached = cachedVector(key) { return .ready(cached) }
        return isFailed(key) ? .missing : .pending
    }

    private func cachedVector(_ key: String) -> VectorGeometry? {
        lock.lock()
        let hit = vectors[key]
        if hit != nil { touch(&vectorOrder, key) }
        lock.unlock()
        return hit
    }

    private func buildVector(at url: URL) -> VectorGeometry? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let hash = MediaDiskCache.hash(data)
        lock.lock()
        let shared = contentVectors[hash]
        lock.unlock()
        if let shared { return shared }
        guard let shape = try? SVGParser.parse(data: data),
              let outline = try? VectorOutline.make(shape) else { return nil }
        let geometry = VectorGeometry(contentHash: hash, outline: outline, grid: OutlineGrid.build(outline))
        lock.lock()
        if contentVectors.count >= 64 { contentVectors.removeAll() }
        contentVectors[hash] = geometry
        lock.unlock()
        return geometry
    }

    private func storeVector(_ key: String, _ value: VectorGeometry?) {
        lock.lock()
        if let value {
            vectors[key] = value
            failed.remove(key)
            touch(&vectorOrder, key)
            while vectorOrder.count > 64, let oldest = vectorOrder.first, oldest != key {
                vectorOrder.removeFirst()
                vectors.removeValue(forKey: oldest)
            }
        } else {
            failed.insert(key)
        }
        release(key)
        lock.unlock()
    }

    /// True when the decode of this photo failed (a bad path or file), so callers stop waiting on it.
    func isFailedImage(urlString: String, maxEdge: Int) -> Bool {
        guard let key = imageKey(urlString: urlString, maxEdge: maxEdge) else { return true }
        return isFailed(key)
    }

    func preloadImage(urlString: String, maxEdge: Int) {
        _ = fetchImage(urlString: urlString, maxEdge: maxEdge, wait: true)
    }

    /// Decode several photos at once (a scene with five photos decodes in about the time of one).
    func preloadImages(urlStrings: [String], maxEdge: Int) {
        let unique = Array(Set(urlStrings))
        guard unique.count > 1 else {
            unique.forEach { preloadImage(urlString: $0, maxEdge: maxEdge) }
            return
        }
        DispatchQueue.concurrentPerform(iterations: unique.count) { index in
            preloadImage(urlString: unique[index], maxEdge: maxEdge)
        }
    }

    func preloadSDF(urlString: String) {
        _ = fetchField(urlString: urlString, wait: true)
    }

    func fetchImage(urlString: String, maxEdge: Int, wait: Bool) -> Fetch<ImageBytes> {
        guard let key = imageKey(urlString: urlString, maxEdge: maxEdge) else { return .missing }
        if let cached = cachedImage(key) { return .ready(cached) }
        if isFailed(key) { return .missing }
        let started = start(key)
        let decode: @Sendable () -> Void = {
            self.storeImage(key, self.sharedImage(urlString: urlString, maxEdge: maxEdge))
        }
        if started {
            if wait {
                decode()
            } else {
                DispatchQueue.global(qos: .userInitiated).async(execute: decode)
                return .pending
            }
        } else if isFailed(key) {
            return .missing
        } else if let cached = cachedImage(key) {
            return .ready(cached)
        } else if wait {
            waitFor(key)
        } else {
            return .pending
        }
        if let cached = cachedImage(key) { return .ready(cached) }
        return isFailed(key) ? .missing : .pending
    }

    func fetchField(urlString: String, wait: Bool) -> Fetch<FieldBytes> {
        guard let key = fieldKey(urlString: urlString) else { return .missing }
        if let cached = cachedField(key) { return .ready(cached) }
        if isFailed(key) { return .missing }
        let started = start(key)
        let decode: @Sendable () -> Void = {
            let decoded = Self.resolve(urlString).flatMap { Self.decodeField(at: $0) }
            self.storeField(key, decoded)
        }
        if started {
            if wait {
                decode()
            } else {
                DispatchQueue.global(qos: .userInitiated).async(execute: decode)
                return .pending
            }
        } else if isFailed(key) {
            return .missing
        } else if let cached = cachedField(key) {
            return .ready(cached)
        } else if wait {
            waitFor(key)
        } else {
            return .pending
        }
        if let cached = cachedField(key) { return .ready(cached) }
        return isFailed(key) ? .missing : .pending
    }

    private func isFailed(_ key: String) -> Bool {
        lock.lock()
        let value = failed.contains(key)
        lock.unlock()
        return value
    }

    /// True when this caller must decode the key.
    private func start(_ key: String) -> Bool {
        lock.lock()
        if owners.contains(key) || images[key] != nil || fields[key] != nil || vectors[key] != nil || failed.contains(key) {
            lock.unlock()
            return false
        }
        owners.insert(key)
        lock.unlock()
        return true
    }

    private func waitFor(_ key: String) {
        lock.lock()
        if !owners.contains(key) {
            lock.unlock()
            return
        }
        let gate = DispatchSemaphore(value: 0)
        waiters[key, default: []].append(gate)
        lock.unlock()
        gate.wait()
    }

    private func cachedImage(_ key: String) -> ImageBytes? {
        lock.lock()
        let hit = images[key]
        if hit != nil { touch(&imageOrder, key) }
        lock.unlock()
        return hit
    }

    private func cachedField(_ key: String) -> FieldBytes? {
        lock.lock()
        let hit = fields[key]
        if hit != nil { touch(&fieldOrder, key) }
        lock.unlock()
        return hit
    }

    private func storeImage(_ key: String, _ value: ImageBytes?) {
        lock.lock()
        if let value {
            if let replaced = images.updateValue(value, forKey: key) { dropHolder(replaced) }
            failed.remove(key)
            imageHolders[ObjectIdentifier(value), default: 0] += 1
            if imageHolders[ObjectIdentifier(value)] == 1 { imageBytes += value.byteCount }
            touch(&imageOrder, key)
            while imageBytes > imageLimit, let oldest = imageOrder.first, oldest != key {
                imageOrder.removeFirst()
                if let removed = images.removeValue(forKey: oldest) { dropHolder(removed) }
            }
        } else {
            failed.insert(key)
        }
        release(key)
        lock.unlock()
    }

    /// Call with `lock` held. The bytes leave the count when the last path key lets go of the photo.
    private func dropHolder(_ image: ImageBytes) {
        let id = ObjectIdentifier(image)
        let left = (imageHolders[id] ?? 1) - 1
        if left > 0 {
            imageHolders[id] = left
        } else {
            imageHolders[id] = nil
            imageBytes -= image.byteCount
        }
    }

    /// The decoded photo for a file, from the first source that has it: another path with the same file
    /// content (in memory), the disk cache, or a decode. The bytes are the same from all three (I-REN-9).
    /// Two callers with the same content and size run one decode; the second waits for the first.
    private func sharedImage(urlString: String, maxEdge: Int) -> ImageBytes? {
        guard let file = Self.file(urlString),
              let hash = MediaDiskCache.contentHash(of: file.url, stamp: file.stamp) else { return nil }
        let contentKey = "content|\(hash)|\(maxEdge)"
        while true {
            lock.lock()
            if let shared = contentImages[contentKey]?.value {
                lock.unlock()
                return shared
            }
            if failedContent.contains(contentKey) {
                lock.unlock()
                return nil
            }
            if contentOwners.insert(contentKey).inserted {
                lock.unlock()
                break
            }
            let gate = DispatchSemaphore(value: 0)
            waiters[contentKey, default: []].append(gate)
            lock.unlock()
            gate.wait()
        }
        let name = MediaDiskCache.name(contentHash: hash, settings: "premul\(maxEdge)", kind: "img")
        var image: ImageBytes?
        if let stored = MediaDiskCache.read(name, bytesPerPixel: 4) {
            image = ImageBytes(width: stored.width, height: stored.height, rgba: stored.payload.withUnsafeBytes { [UInt8]($0) })
        } else if let decoded = Self.decodeImage(at: file.url, maxEdge: maxEdge) {
            image = decoded
            MediaDiskCache.write(name, width: decoded.width, height: decoded.height, payload: Data(decoded.rgba))
        }
        lock.lock()
        if let image {
            contentImages[contentKey] = WeakImage(value: image)
        } else {
            failedContent.insert(contentKey)
        }
        contentOwners.remove(contentKey)
        let gates = waiters.removeValue(forKey: contentKey) ?? []
        lock.unlock()
        gates.forEach { $0.signal() }
        // A waiter must find the photo alive: the caller stores it under its path key before it returns it.
        return image
    }

    private func storeField(_ key: String, _ value: FieldBytes?) {
        lock.lock()
        if let value {
            fields[key] = value
            failed.remove(key)
            touch(&fieldOrder, key)
            while fieldOrder.count > 32, let oldest = fieldOrder.first, oldest != key {
                fieldOrder.removeFirst()
                fields.removeValue(forKey: oldest)
            }
        } else {
            failed.insert(key)
        }
        release(key)
        lock.unlock()
    }

    private func release(_ key: String) {
        owners.remove(key)
        let gates = waiters.removeValue(forKey: key) ?? []
        for gate in gates {
            gate.signal()
        }
    }

    private func touch(_ order: inout [String], _ key: String) {
        order.removeAll { $0 == key }
        order.append(key)
    }

    private struct FileStamp {
        var url: URL
        var path: String
        var stamp: String
    }

    /// The file a scene path names: an absolute path or a `file:` URL. `http` and `https` are not downloaded.
    /// A scene's bare file names become absolute paths before they get here (`SceneDocument.resolvingFiles`).
    static func resolve(_ text: String) -> URL? {
        directURL(text)
    }

    private static func directURL(_ text: String) -> URL? {
        if text.hasPrefix("file:") {
            return URL(string: text)
        }
        if text.hasPrefix("/") {
            return URL(fileURLWithPath: text)
        }
        if text.hasPrefix("http://") || text.hasPrefix("https://") {
            return nil
        }
        if text.isEmpty { return nil }
        return URL(fileURLWithPath: text)
    }

    private static func file(_ text: String) -> FileStamp? {
        guard let url = resolve(text) else { return nil }
        let path = url.path
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let time = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let size = values?.fileSize ?? 0
        return FileStamp(url: url, path: path, stamp: "\(time)|\(size)")
    }

    /// Decode a photo to RGBA8, premultiplied alpha (I-REN-7): the GPU filters and builds mips from these
    /// bytes, and filtering straight alpha mixes the black of transparent texels into a cutout's edge.
    /// `maxEdge` > 0 asks for a reduced size: JPEG files are decoded with ImageIO's subsample factor
    /// (1, 2, 4, 8: scaled DCT, 3 to 6x cheaper than a full decode) at the largest factor that keeps the
    /// long edge at or above `maxEdge`; if that is still well above `maxEdge` (an explicit small size, like
    /// a preview), it is resampled down to `maxEdge`. Other formats are decoded whole and resampled by Core
    /// Graphics into the premultiplied context: a subsampled PNG cutout came back with dark edges (measured).
    private static func decodeImage(at url: URL, maxEdge: Int) -> ImageBytes? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        var factor = 1
        if maxEdge > 0, (CGImageSourceGetType(source) as String?) == "public.jpeg",
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let pixelWidth = properties[kCGImagePropertyPixelWidth] as? Int,
           let pixelHeight = properties[kCGImagePropertyPixelHeight] as? Int {
            let longEdge = max(pixelWidth, pixelHeight)
            for candidate in [8, 4, 2] where longEdge / candidate >= maxEdge { factor = candidate; break }
        }
        let options: [CFString: Any]? = factor > 1 ? [kCGImageSourceSubsampleFactor: factor] : nil
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary?) else { return nil }
        var width = image.width
        var height = image.height
        guard width > 0, height > 0 else { return nil }
        // An explicit small size: resample the (subsampled) decode down to it.
        if maxEdge > 0, max(width, height) * 4 > maxEdge * 5 {
            let scale = Double(maxEdge) / Double(max(width, height))
            width = max(1, Int((Double(width) * scale).rounded()))
            height = max(1, Int((Double(height) * scale).rounded()))
        }
        let opaque: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: opaque = true
        default: opaque = false
        }
        let rowBytes = width * 4
        var bytes = [UInt8](repeating: 0, count: rowBytes * height)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: rowBytes,
            space: colorSpace,
            bitmapInfo: (opaque ? CGImageAlphaInfo.noneSkipLast : CGImageAlphaInfo.premultipliedLast).rawValue
        ) else { return nil }
        // A photo with alpha resamples at .medium: .high left a light halo round a cutout edge (measured).
        context.interpolationQuality = opaque ? .high : .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        if opaque {
            // noneSkipLast leaves the pad byte undefined. Opaque photos are alpha 1.
            PixelOps.fillAlpha(&bytes)
        }
        return ImageBytes(width: width, height: height, rgba: bytes)
    }

    /// A decode that uses no cache (tests compare a cached photo with it).
    static func freshDecode(at url: URL, maxEdge: Int) -> ImageBytes? {
        decodeImage(at: url, maxEdge: maxEdge)
    }

    private static let vectorCompiler: SDFCompiler? = try? SDFCompiler()

    /// A vector file becomes a 512 field at load time: the same layout the web `.bin` files have
    /// (viewBox letterboxed into the middle 90 %, negative inside, row 0 at the top).
    private static func decodeVectorField(at url: URL) -> FieldBytes? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        // The GPU compile takes 3 to 20 ms for each file. Its result is kept on disk by file content.
        let name = MediaDiskCache.name(contentHash: MediaDiskCache.hash(data), settings: "web\(SDFFile.version)", kind: "fld")
        if let stored = MediaDiskCache.read(name, bytesPerPixel: 4) {
            let values = stored.payload.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            return FieldBytes(width: stored.width, height: stored.height, values: values)
        }
        guard let compiler = vectorCompiler,
              let shape = try? SVGParser.parse(data: data),
              let field = try? compiler.compile(shape, options: .webCompatible),
              let values = try? compiler.readDistances(field) else { return nil }
        let width = field.texture.width, height = field.texture.height
        MediaDiskCache.write(name, width: width, height: height, payload: values.withUnsafeBytes { Data($0) })
        return FieldBytes(width: width, height: height, values: values)
    }

    private static func decodeField(at url: URL) -> FieldBytes? {
        // An .svg Glass shape is not a field: it reaches Glass as an outline (`fetchVector`, I-VEC-LIVE).
        // `decodeVectorField` stays for the banner mask `sdf` source (`MaskSpec`), the only field reader of an .svg left.
        if url.pathExtension.lowercased() == "svg" { return decodeVectorField(at: url) }
        let size = 512
        let count = size * size
        guard let data = try? Data(contentsOf: url), data.count == count * 2 else { return nil }
        var field = [Float](repeating: 0, count: count)
        // value / 32767.5 - 1, by vDSP: a Swift loop over 262,144 values is slow in a Debug build.
        data.withUnsafeBytes { raw in
            let words = raw.bindMemory(to: UInt16.self)
            guard words.count >= count, let source = words.baseAddress else { return }
            field.withUnsafeMutableBufferPointer { out in
                guard let destination = out.baseAddress else { return }
                vDSP_vfltu16(source, 1, destination, 1, vDSP_Length(count))
                var scale: Float = 1 / 32767.5
                var offset: Float = -1
                vDSP_vsmsa(destination, 1, &scale, &offset, destination, 1, vDSP_Length(count))
            }
        }
        return FieldBytes(width: size, height: size, values: field)
    }
}
