import CryptoKit
import Foundation
import ImageIO
import SwiftUI

/// Two-tier (memory + disk) image cache with in-flight request coalescing.
actor ImageCache {
    static let shared = ImageCache()
    typealias CachedImageHandler = @MainActor @Sendable (PlatformImage) -> Void

    /// 03-F11: the disk tier used to grow without bound — only the memory
    /// `NSCache` had a limit. Same shape as `AudioCache.enforce()`: a
    /// capacity plus least-recently-used eviction by mtime. 500 MB matches
    /// the audio cache default; covers are small, so this is generous and
    /// only bites after long accumulation.
    static let defaultMaximumDiskBytes: Int64 = 500 * 1_000_000

    private nonisolated(unsafe) let memory = NSCache<NSString, PlatformImage>()
    nonisolated let directory: URL
    private let session: URLSession
    private let offlineArtwork: @Sendable (URL) async -> Data?
    private var generation: UInt64 = 0
    /// 0 means unlimited, like `EngineAudioCache.limitBytes`.
    private var maximumDiskBytes: Int64
    private struct Request {
        let generation: UInt64
        let task: Task<PlatformImage?, Never>
    }
    private var inflight: [String: Request] = [:]

    init(directory: URL = HAoPaths.imageCache, session: URLSession = .shared,
         maximumDiskBytes: Int64 = ImageCache.defaultMaximumDiskBytes,
         offlineArtwork: @escaping @Sendable (URL) async -> Data? = { await ImageCache.loadOfflineArtwork(for: $0) }) {
        self.directory = directory
        self.session = session
        self.maximumDiskBytes = max(0, maximumDiskBytes)
        self.offlineArtwork = offlineArtwork
        #if os(macOS)
        // Small decoded covers for a large playlist can fit within the byte
        // budget; avoid evicting them after scrolling only a few hundred songs.
        memory.countLimit = 2_000
        #else
        memory.countLimit = 300
        #endif
        memory.totalCostLimit = 64 * 1024 * 1024
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private static func loadOfflineArtwork(for url: URL) async -> Data? {
        guard let scope = await MainActor.run(body: { AccountStore.shared.offlineScope }) else { return nil }
        return await OfflineMetadataStore.shared.artwork(url: url, scope: scope)
    }

    /// Surface local pixels before waiting for a larger version. The returned
    /// image still prefers the requested resolution, including after reconnect.
    func image(for url: URL, onCachedImage: CachedImageHandler? = nil) async -> PlatformImage? {
        let memoryKey = url.absoluteString as NSString
        if let cached = memory.object(forKey: memoryKey) {
            return cached
        }
        let key = Self.cacheKey(for: url)
        // On macOS a ByteDance URL carries its requested size in a local
        // fragment; the disk file and the network request use the bare
        // source URL so every size shares one cached response.
        let diskKey = Self.cacheKey(for: url.imageSourceURL)
        let requestGeneration = generation
        // The exact file, decoded once: it is both the preview and the answer.
        let exact = onCachedImage == nil ? nil : diskImage(for: diskKey, requestedURL: url)
        if let onCachedImage, let preview = exact ?? cachedVariant(for: url) {
            // A liked cover's preview is composed too, so the plain cover
            // never flashes before the heart lands.
            await onCachedImage(Self.likedFallback(preview, for: url) ?? preview)
        }
        guard !Task.isCancelled else { return nil }
        // Delivering the preview hops to MainActor; another caller may have
        // completed the exact request while this actor was suspended.
        if let cached = memory.object(forKey: memoryKey) { return cached }
        if let existing = inflight[key] {
            let result = await existing.task.value
            return result ?? Self.likedFallback(cachedVariant(for: url), for: url)
        }
        let task = Task<PlatformImage?, Never> { [self] in
            let fileURL = directory.appendingPathComponent(diskKey)
            var source: PlatformImage?
            if let image = exact ?? diskImage(for: diskKey, requestedURL: url) {
                source = image
            } else if let data = await offlineArtwork(url.imageSourceURL),
                      let image = Self.decode(data, for: url) {
                source = image
            } else if let (data, response) = try? await session.data(from: url.imageSourceURL),
                      (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                      let image = Self.decode(data, for: url) {
                if generation == requestGeneration {
                    try? data.write(to: fileURL, options: .atomic)
                    // 03-F11: evict oldest-first right after a write, on this
                    // actor — never on the main thread, and never a full
                    // rescan per read (`usage()` stays a pure measurement).
                    await enforceDiskLimit()
                }
                source = image
            }
            // A liked-playlist cover is composed here (first-track cover
            // dimmed + white heart). The disk file keeps the plain source
            // image; only the in-memory result under the marked URL is
            // composed — and every caller sharing this task gets the same
            // composed image.
            if url.isLikedPlaylistCover { return source.flatMap(Self.likedCoverComposed(from:)) }
            return source
        }
        inflight[key] = Request(generation: requestGeneration, task: task)
        let result = await task.value
        if inflight[key]?.generation == requestGeneration { inflight[key] = nil }
        if generation == requestGeneration, let result {
            let width = result.size.width
            let height = result.size.height
            memory.setObject(result, forKey: memoryKey,
                             cost: Int(width * height * 4))
        }
        // Do not store a smaller fallback under the requested size: a later
        // online request must still be able to fetch the full-resolution image.
        return result ?? Self.likedFallback(cachedVariant(for: url), for: url)
    }

    private func diskImage(for key: String, requestedURL: URL) -> PlatformImage? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(key)) else { return nil }
        return Self.decode(data, for: requestedURL)
    }

    private static func thumbnailLimit(for url: URL) -> Int? {
        if let limit = url.localImagePixelLimit { return limit }
        guard let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "param" })?.value else { return nil }
        let dimensions = value.split(separator: "y", omittingEmptySubsequences: false)
        guard dimensions.count == 2, let width = Int(dimensions[0]), let height = Int(dimensions[1]),
              width > 0, height > 0 else { return nil }
        return max(width, height)
    }

    /// A CDN size hint is not a decode limit: offline artwork and older cache
    /// variants can contain the original cover. Decode thumbnails on this
    /// actor before SwiftUI displays them, with a bounded pixel allocation.
    private static func decode(_ data: Data, for url: URL) -> PlatformImage? {
        guard let limit = thumbnailLimit(for: url) else { return PlatformImage(data: data) }
        guard let source = CGImageSourceCreateWithData(data as CFData, [
            kCGImageSourceShouldCache: false,
        ] as CFDictionary), let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary) else { return nil }
        return platformImage(image)
    }

    private static func platformImage(_ image: CGImage) -> PlatformImage {
        #if os(macOS)
        return PlatformImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        #else
        return PlatformImage(cgImage: image)
        #endif
    }

    private static func preview(_ image: PlatformImage, for url: URL) -> PlatformImage? {
        guard let limit = thumbnailLimit(for: url) else { return image }
        #if os(macOS)
        guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        #else
        guard let pixels = image.cgImage else { return nil }
        #endif
        guard max(pixels.width, pixels.height) > limit else { return image }
        let scale = Double(limit) / Double(max(pixels.width, pixels.height))
        let width = max(1, Int(Double(pixels.width) * scale))
        let height = max(1, Int(Double(pixels.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(pixels, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let thumbnail = context.makeImage() else { return nil }
        #if os(macOS)
        return platformImage(thumbnail)
        #else
        return PlatformImage(cgImage: thumbnail, scale: 1, orientation: image.imageOrientation)
        #endif
    }

    /// Composes a fallback (uncached-variant) image for a liked cover. The
    /// task result itself is already composed — never run this on it, or
    /// the cover dims and the heart draws twice.
    private static func likedFallback(_ image: PlatformImage?, for url: URL) -> PlatformImage? {
        guard let image, url.isLikedPlaylistCover else { return image }
        return likedCoverComposed(from: image)
    }

    /// Composes a liked-playlist cover in code: the first-track cover dimmed
    /// 20% with a white heart on top. HAo's own heart geometry (0.4x the
    /// shorter side, centered a touch above middle, soft shadow) — the dim
    /// plus the shadow keep the white heart readable on light covers too.
    /// Returns nil if the image can't be drawn.
    private static func likedCoverComposed(from image: PlatformImage) -> PlatformImage? {
        #if os(macOS)
        guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        #else
        guard let pixels = image.cgImage else { return nil }
        #endif
        let width = pixels.width, height = pixels.height
        guard width > 0, height > 0 else { return nil }
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(pixels, in: rect)
        context.setFillColor(CGColor(gray: 0, alpha: 0.2))
        context.fill(rect)
        let side = min(CGFloat(width), CGFloat(height)) * 0.4
        let center = CGPoint(x: rect.midX, y: rect.midY + rect.height * 0.04)
        context.setShadow(offset: CGSize(width: 0, height: -side * 0.03), blur: side * 0.08,
                          color: CGColor(gray: 0, alpha: 0.35))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.addPath(heartPath(center: center, side: side))
        context.fillPath()
        guard let composed = context.makeImage() else { return nil }
        #if os(macOS)
        return platformImage(composed)
        #else
        return PlatformImage(cgImage: composed, scale: 1, orientation: image.imageOrientation)
        #endif
    }

    /// A heart in the context's (y-up) coordinate space: the bottom tip,
    /// two lobes, back to the tip. HAo's own control points.
    private static func heartPath(center: CGPoint, side: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let cx = center.x, cy = center.y
        let hw = side / 2, hh = side / 2
        path.move(to: CGPoint(x: cx, y: cy - hh))
        path.addCurve(to: CGPoint(x: cx - hw, y: cy + hh * 0.15),
                      control1: CGPoint(x: cx - hw * 0.55, y: cy - hh * 0.55),
                      control2: CGPoint(x: cx - hw, y: cy - hh * 0.35))
        path.addCurve(to: CGPoint(x: cx, y: cy + hh * 0.35),
                      control1: CGPoint(x: cx - hw, y: cy + hh * 0.55),
                      control2: CGPoint(x: cx - hw * 0.45, y: cy + hh * 0.35))
        path.addCurve(to: CGPoint(x: cx + hw, y: cy + hh * 0.15),
                      control1: CGPoint(x: cx + hw * 0.45, y: cy + hh * 0.35),
                      control2: CGPoint(x: cx + hw, y: cy + hh * 0.55))
        path.addCurve(to: CGPoint(x: cx, y: cy - hh),
                      control1: CGPoint(x: cx + hw, y: cy - hh * 0.35),
                      control2: CGPoint(x: cx + hw * 0.55, y: cy - hh * 0.55))
        path.closeSubpath()
        return path
    }

    private func cachedVariant(for url: URL) -> PlatformImage? {
        // A liked-cover URL carries a local marker; its variants live under
        // the bare source URL (the disk file is the plain source image, and
        // a memory hit must be the source too — the caller composes exactly
        // once, so a composed variant must never come back through here).
        let url = url.removingLikedPlaylistCoverMarker()
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.queryItems?.contains(where: { $0.name == "param" }) == true else { return nil }
        let otherItems = components.queryItems?.filter { $0.name != "param" } ?? []
        // Sizes used by app surfaces, including existing on-disk caches from
        // before cross-size fallback. Probe largest first without a disk scan.
        let sizes = [1024, 768, 640, 512, 384, 256, 160, 128, 120, 96, 80, 64, 48]
        for size in [nil] + sizes.map(Optional.some) {
            components.queryItems = otherItems + (size.map { [URLQueryItem(name: "param", value: "\($0)y\($0)")] } ?? [])
            if components.queryItems?.isEmpty == true { components.queryItems = nil }
            guard let candidate = components.url, candidate != url else { continue }
            if let image = memory.object(forKey: candidate.absoluteString as NSString),
               let preview = Self.preview(image, for: url) { return preview }
            let key = Self.cacheKey(for: candidate)
            if let image = diskImage(for: key, requestedURL: url) { return image }
        }
        return nil
    }

    func usage() throws -> CacheUsage {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        let bytes = files.reduce(Int64(0)) { total, file in
            total + Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return CacheUsage(bytes: bytes)
    }

    /// Deletes least-recently-used disk images (by mtime) until usage fits
    /// `maximumDiskBytes`. Runs on this actor, only after a write lands;
    /// a read never triggers a directory scan. Files being written right
    /// now are the newest by mtime, so eviction naturally spares them.
    private func enforceDiskLimit() {
        guard maximumDiskBytes > 0 else { return }
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        var entries: [(url: URL, size: Int64, modified: Date)] = []
        var total: Int64 = 0
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: keys),
                  (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true else { continue }
            let size = Int64(values.fileSize ?? 0)
            entries.append((url, size, values.contentModificationDate ?? .distantPast))
            total += size
        }
        guard total > maximumDiskBytes else { return }
        for entry in entries.sorted(by: { $0.modified < $1.modified }) {
            guard total > maximumDiskBytes else { break }
            if (try? FileManager.default.removeItem(at: entry.url)) != nil { total -= entry.size }
        }
    }

    /// Existing views may finish loading their image, but requests started
    /// before the clear cannot refill either disk or memory caches afterwards.
    func clear() throws {
        generation += 1
        memory.removeAllObjects()
        if FileManager.default.fileExists(atPath: directory.path) {
            let info = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard info.isDirectory == true, info.isSymbolicLink != true else { throw OfflineAudioError.invalidResource }
            try FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Synchronous in-memory lookup — safe off the actor (`NSCache` is
    /// thread-safe). Returns nil unless the image is resident in memory; use
    /// `image(for:)` for disk/network loads.
    nonisolated func cachedImage(for url: URL) -> PlatformImage? {
        // Hashing is only necessary for disk filenames, not hot row lookups.
        memory.object(forKey: url.absoluteString as NSString)
    }

    private static func cacheKey(for url: URL) -> String {
        let digest = Insecure.MD5.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Keep pixels bound to their source, even while SwiftUI reuses a view for a
/// different URL or a cancelled request finishes after the next one starts.
struct CachedImageState {
    private(set) var url: URL?
    private var image: PlatformImage?

    init(url: URL? = nil, image: PlatformImage? = nil) {
        self.url = url
        self.image = image
    }

    func image(for url: URL?) -> PlatformImage? {
        guard let url, self.url == url else { return nil }
        return image
    }

    mutating func finish(_ image: PlatformImage?, for url: URL) {
        guard self.url == url else { return }
        self.image = image
    }
}

/// AsyncImage replacement backed by `ImageCache`, with a crossfade reveal.
struct CachedAsyncImage<Placeholder: View>: View {
    let url: URL?
    var animated: Bool = true
    @ViewBuilder var placeholder: () -> Placeholder

    @State private var imageState: CachedImageState

    init(url: URL?, animated: Bool = true,
         @ViewBuilder placeholder: @escaping () -> Placeholder) {
        self.url = url
        self.animated = animated
        self.placeholder = placeholder
        // Seed from the in-memory cache so a re-created view (e.g. the iOS 26
        // tab-bar accessory rebuilt on a tab switch, #46) shows already-decoded
        // artwork immediately instead of flashing the placeholder.
        let seeded = url.flatMap { ImageCache.shared.cachedImage(for: $0) }
        _imageState = State(initialValue: CachedImageState(url: url, image: seeded))
    }

    var body: some View {
        ZStack {
            placeholder()
            // A reused row keeps its State. Resolve an already decoded cover
            // synchronously when the URL changes, before the new task runs.
            if let image = imageState.image(for: url) ?? url.flatMap({ ImageCache.shared.cachedImage(for: $0) }) {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(animated ? .opacity.animation(AppAnimation.quick) : .identity)
            }
        }
        .task(id: url) {
            guard let url else {
                imageState = CachedImageState()
                return
            }
            // Synchronous memory hit first — no actor hop, no placeholder frame.
            let memoryHit = ImageCache.shared.cachedImage(for: url)
            if imageState.url != url || memoryHit != nil {
                imageState = CachedImageState(url: url, image: memoryHit)
            }
            guard memoryHit == nil else { return }
            let cached = await ImageCache.shared.image(for: url) { preview in
                guard !Task.isCancelled else { return }
                imageState.finish(preview, for: url)
            }
            guard !Task.isCancelled, let cached else { return }
            imageState.finish(cached, for: url)
        }
    }
}

extension CachedAsyncImage where Placeholder == AnyView {
    /// Default placeholder: a quiet neutral fill with a music note sized to
    /// the surface — 28% of the smaller side, floored at 12pt, so a 48pt
    /// thumb gets a ~13pt note and a 230pt feature card a ~64pt one,
    /// instead of the old fixed 20pt note at every size.
    init(url: URL?, animated: Bool = true) {
        self.init(url: url, animated: animated) {
            AnyView(
                GeometryReader { proxy in
                    ZStack {
                        Rectangle().fill(.quaternary.opacity(0.5))
                        Image(systemName: "music.note")
                            .font(.system(size: max(12, min(proxy.size.width, proxy.size.height) * 0.28), weight: .medium))
                            .foregroundStyle(.quaternary)
                    }
                }
            )
        }
    }
}
