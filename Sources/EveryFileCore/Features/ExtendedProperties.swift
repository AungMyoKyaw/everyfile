import AVFoundation
import Foundation
import ImageIO
import Synchronization

public struct ExtendedMediaProperties: Sendable, Codable, Equatable {
    public let width: Int?
    public let height: Int?
    public let durationSeconds: Double?
    public let cameraModel: String?

    public init(
        width: Int? = nil,
        height: Int? = nil,
        durationSeconds: Double? = nil,
        cameraModel: String? = nil
    ) {
        self.width = width
        self.height = height
        self.durationSeconds = durationSeconds
        self.cameraModel = cameraModel
    }
}

/// On-demand, cached extended media property reader (v1.2) using native `ImageIO` and `AVFoundation`.
/// Strictly skips `SF_DATALESS` cloud files so reading properties never hydrates iCloud files.
public final class ExtendedPropertyStore: Sendable {
    public static let shared = ExtendedPropertyStore()

    private let cache = Mutex<[String: ExtendedMediaProperties]>([:])

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp", "raw", "dng", "cr2", "nef", "arw"
    ]
    private static let mediaExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "webm", "avi", "mp3", "m4a", "wav", "flac", "aac", "ogg", "aiff"
    ]

    public init() {}

    public func properties(for path: String, extension ext: String, flags: EntryFlags = []) -> ExtendedMediaProperties? {
        guard !flags.contains(.isDirectory), !flags.contains(.isDatalessCloud) else { return nil }
        let lowerExt = ext.lowercased()
        let isImg = Self.imageExtensions.contains(lowerExt)
        let isMedia = Self.mediaExtensions.contains(lowerExt)
        guard isImg || isMedia else { return nil }

        if let cached = cache.withLock({ $0[path] }) {
            return cached
        }

        // Verify file is not SF_DATALESS on disk
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_flags & 0x4000_0000) == 0 else { return nil }

        let url = URL(fileURLWithPath: path)
        let props: ExtendedMediaProperties
        if isImg {
            props = readImageProperties(url: url)
        } else {
            props = readMediaProperties(url: url)
        }
        cache.withLock { $0[path] = props }
        return props
    }

    public func clearCache() {
        cache.withLock { $0.removeAll() }
    }

    private func readImageProperties(url: URL) -> ExtendedMediaProperties {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary),
              let dict = CGImageSourceCopyPropertiesAtIndex(source, 0, opts as CFDictionary) as? [CFString: Any] else {
            return ExtendedMediaProperties()
        }
        let width = (dict[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
        let height = (dict[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        let tiff = dict[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let model = tiff?[kCGImagePropertyTIFFModel] as? String
        return ExtendedMediaProperties(width: width, height: height, durationSeconds: nil, cameraModel: model)
    }

    private func readMediaProperties(url: URL) -> ExtendedMediaProperties {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let sem = DispatchSemaphore(value: 0)
        let box = Mutex<ExtendedMediaProperties>(ExtendedMediaProperties())
        Task.detached(priority: .utility) {
            let durationVal = try? await asset.load(.duration)
            var secs: Double?
            if let d = durationVal, d.isNumeric && d.seconds.isFinite && d.seconds >= 0 {
                secs = d.seconds
            }
            var w: Int?
            var h: Int?
            if let tracks = try? await asset.loadTracks(withMediaType: .video), let first = tracks.first {
                if let size = try? await first.load(.naturalSize) {
                    w = Int(abs(size.width))
                    h = Int(abs(size.height))
                }
            }
            box.withLock { $0 = ExtendedMediaProperties(width: w, height: h, durationSeconds: secs) }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + .seconds(2))
        return box.withLock { $0 }
    }
}
