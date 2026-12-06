import AppKit
import Foundation
import ImageIO

/// Decoded images survive thumbnail/full-image view changes; URLCache also persists HTTP data.
/// Both caches are bounded so browsing galleries does not retain an entire library in memory.
@MainActor
final class CachedGalleryImageLoader {
    static let shared = CachedGalleryImageLoader()
    private let images = NSCache<NSURL, NSImage>()
    private var pending: [URL: Task<NSImage?, Never>] = [:]
    private let thumbnails = NSCache<NSString, NSImage>()
    private var pendingThumbnails: [String: Task<NSImage?, Never>] = [:]
    private let session: URLSession

    private init() {
        images.totalCostLimit = 64 * 1024 * 1024
        images.countLimit = 40
        thumbnails.totalCostLimit = 16 * 1024 * 1024
        thumbnails.countLimit = 256
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 64 * 1024 * 1024,
                                          diskPath: "HighballGallery")
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        session = URLSession(configuration: configuration)
    }

    /// Library rows need only a small bitmap, including when the source is a custom cover.
    func thumbnail(at url: URL, version: Int = 0) async -> NSImage? {
        let key = "\(version):\(url.absoluteString)"
        if let image = thumbnails.object(forKey: key as NSString) { return image }
        if let task = pendingThumbnails[key] { return await task.value }
        let task = Task<NSImage?, Never> {
            let data: Data
            if url.isFileURL {
                guard let stored = await Task.detached(priority: .utility, operation: {
                    try? Data(contentsOf: url)
                }).value else { return nil }
                data = stored
            } else {
                guard let (received, response) = try? await session.data(from: url),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      received.count <= 15 * 1024 * 1024 else { return nil }
                data = received
            }
            let bitmap = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil as CGImage? }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 256,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true
                ] as CFDictionary)
            }.value
            guard let bitmap else { return nil }
            let image = NSImage(cgImage: bitmap, size: .zero)
            thumbnails.setObject(image, forKey: key as NSString, cost: bitmap.bytesPerRow * bitmap.height)
            return image
        }
        pendingThumbnails[key] = task
        let image = await task.value
        pendingThumbnails[key] = nil
        return image
    }

    func image(at url: URL) async -> NSImage? {
        if let image = images.object(forKey: url as NSURL) { return image }
        if let task = pending[url] { return await task.value }
        let task = Task<NSImage?, Never> {
            guard let (data, response) = try? await session.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  data.count <= 15 * 1024 * 1024, let image = NSImage(data: data) else { return nil }
            let pixels = image.representations.map { $0.pixelsWide * $0.pixelsHigh * 4 }.max() ?? data.count
            images.setObject(image, forKey: url as NSURL, cost: pixels)
            return image
        }
        pending[url] = task
        let image = await task.value
        pending[url] = nil
        return image
    }
}
