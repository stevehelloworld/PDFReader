import CoreFoundation
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import ZIPFoundation

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - File Type Identification

extension UTType {
    static let cbz = UTType(importedAs: "steveyeh.PDFViewer.cbz", conformingTo: .zip)

    static var supportedCBZTypes: [UTType] {
        var candidates: [UTType] = [.cbz]
        if let preferred = UTType(filenameExtension: "cbz", conformingTo: .data) {
            candidates.append(preferred)
        }
        if let generic = UTType(filenameExtension: "cbz") {
            candidates.append(generic)
        }
        for identifier in ["com.macitbetter.cbz-archive", "org.comicbook.cbz", "public.cbz", "cx.c3.cbz-archive"] {
            if let type = UTType(identifier) {
                candidates.append(type)
            }
        }
        candidates.append(contentsOf: UTType.types(tag: "cbz", tagClass: .filenameExtension, conformingTo: nil))

        var deduplicated: [UTType] = []
        var seenIdentifiers: Set<String> = []
        for type in candidates {
            if seenIdentifiers.insert(type.identifier).inserted {
                deduplicated.append(type)
            }
        }
        return deduplicated
    }

    static var supportedDocumentTypes: [UTType] {
        [.pdf] + supportedCBZTypes
    }
}

enum ComicFileFormat {
    static func isCBZ(contentType: UTType) -> Bool {
        if contentType.preferredFilenameExtension?.lowercased() == "cbz" {
            return true
        }
        if contentType.tags[.filenameExtension]?.contains(where: { $0.lowercased() == "cbz" }) == true {
            return true
        }
        return UTType.supportedCBZTypes.contains { contentType.conforms(to: $0) }
    }

    static func isCBZ(url: URL) -> Bool {
        if url.pathExtension.lowercased() == "cbz" {
            return true
        }
        if let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
           isCBZ(contentType: contentType) {
            return true
        }
        return false
    }

    static func isSupportedDocument(url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" || ext == "cbz" {
            return true
        }
        if let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
            return contentType.conforms(to: .pdf) || isCBZ(contentType: contentType)
        }
        return false
    }
}

// MARK: - Safety Limits & Errors

enum ComicArchiveLimits {
    static let maxEntryUncompressedBytes: Int = 64 * 1024 * 1024
    static let maxTotalUncompressedBytes: UInt64 = 512 * 1024 * 1024
    static let maxReserveCapacityBytes: Int = 16 * 1024 * 1024
    static let maxProbeBytes: Int = 2 * 1024 * 1024
    static let nonImageBailMinBytes: Int = 4 * 1024

    static func safeReserveCapacity(
        uncompressedSize: UInt64,
        maxReserveBytes: Int = maxReserveCapacityBytes
    ) -> Int {
        guard maxReserveBytes > 0, uncompressedSize > 0 else {
            return 0
        }
        return Int(min(uncompressedSize, UInt64(maxReserveBytes)))
    }
}

enum ComicArchiveError: LocalizedError, Equatable {
    case encrypted
    case multiVolume
    case noImages
    case sizeLimitExceeded
    case unreadable

    var errorDescription: String? {
        switch self {
        case .encrypted:
            return String(localized: "此 CBZ 檔案已加密或受密碼保護，無法開啟")
        case .multiVolume:
            return String(localized: "不支援分卷壓縮的 CBZ 檔案")
        case .noImages:
            return String(localized: "此 CBZ 檔案中沒有可顯示的圖片")
        case .sizeLimitExceeded:
            return String(localized: "CBZ 檔案超過大小安全上限，無法開啟")
        case .unreadable:
            return String(localized: "無效的 CBZ 檔案或檔案已損壞")
        }
    }
}

// MARK: - Thread-Safe Archive Reader & Image Cache

final class ComicArchiveReader: @unchecked Sendable {
    private final class CachedCGImage {
        let image: CGImage
        init(_ image: CGImage) {
            self.image = image
        }
    }

    enum ImageCacheKind {
        case reader
        case thumbnail
    }

    let archiveURL: URL
    private let lock = NSLock()
    private var archive: Archive?
    private let entriesByPath: [String: Entry]
    private let maxEntryBytes: Int
    private let imageCache = NSCache<NSString, CachedCGImage>()
    private let thumbnailCache = NSCache<NSString, CachedCGImage>()

    init(
        archiveURL: URL,
        archive: Archive,
        entriesByPath: [String: Entry],
        maxEntryBytes: Int = ComicArchiveLimits.maxEntryUncompressedBytes,
        readerCacheCountLimit: Int = 40,
        thumbnailCacheCountLimit: Int = 120
    ) {
        self.archiveURL = archiveURL
        self.archive = archive
        self.entriesByPath = entriesByPath
        self.maxEntryBytes = maxEntryBytes
        imageCache.countLimit = max(1, readerCacheCountLimit)
        thumbnailCache.countLimit = max(1, thumbnailCacheCountLimit)
        #if os(iOS)
        imageCache.totalCostLimit = 128 * 1024 * 1024
        thumbnailCache.totalCostLimit = 24 * 1024 * 1024
        #else
        imageCache.totalCostLimit = 256 * 1024 * 1024
        thumbnailCache.totalCostLimit = 48 * 1024 * 1024
        #endif
    }

    func extractData(for entryPath: String) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        guard let entry = entriesByPath[entryPath] else {
            throw ComicArchiveError.unreadable
        }

        let activeArchive: Archive
        if let existing = archive {
            activeArchive = existing
        } else {
            activeArchive = try Archive(url: archiveURL, accessMode: .read)
            archive = activeArchive
        }

        return try ComicArchiveDocument.extractEntryData(
            entry: entry,
            in: activeArchive,
            maxEntryBytes: maxEntryBytes
        )
    }

    func decodedImage(
        for entryPath: String,
        maxPixelSize: Int,
        cacheKind: ImageCacheKind = .reader
    ) -> CGImage? {
        let clampedPixels = min(max(1, maxPixelSize), ComicImagePage.maxPixelEdge)
        let cache = cacheKind == .thumbnail ? thumbnailCache : imageCache
        let cacheKey = "\(entryPath)#\(clampedPixels)" as NSString
        if let cached = cache.object(forKey: cacheKey) {
            return cached.image
        }

        guard let data = try? extractData(for: entryPath),
              let cgImage = Self.downsampleImage(from: data, maxPixelSize: clampedPixels)
        else {
            return nil
        }

        let cost = max(1, cgImage.bytesPerRow * cgImage.height)
        cache.setObject(CachedCGImage(cgImage), forKey: cacheKey, cost: cost)
        return cgImage
    }

    func cachedImage(
        for entryPath: String,
        maxPixelSize: Int,
        cacheKind: ImageCacheKind
    ) -> CGImage? {
        let clampedPixels = min(max(1, maxPixelSize), ComicImagePage.maxPixelEdge)
        let cache = cacheKind == .thumbnail ? thumbnailCache : imageCache
        let cacheKey = "\(entryPath)#\(clampedPixels)" as NSString
        return cache.object(forKey: cacheKey)?.image
    }

    static func downsampleImage(from data: Data, maxPixelSize: Int) -> CGImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }

        let clampedPixels = min(max(1, maxPixelSize), ComicImagePage.maxPixelEdge)
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: clampedPixels
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
    }

    /// Flattens images with alpha onto an opaque white background so transparent PNG thumbnails
    /// remain legible on dark surfaces and don't show black/transparent backgrounds.
    static func compositedOnWhiteBackground(_ cgImage: CGImage) -> CGImage {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return cgImage }

        switch cgImage.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return cgImage
        default:
            break
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return cgImage
        }

        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(rect)
        context.interpolationQuality = .high
        context.draw(cgImage, in: rect)
        return context.makeImage() ?? cgImage
    }
}

// MARK: - Lazy Image PDFPage

final class ComicImagePage: PDFPage {
    let archiveURL: URL
    let entryPath: String

    private let pageBounds: CGRect
    private let reader: ComicArchiveReader?

    static let maxPixelEdge: Int = 8192

    private static let pixelBuckets: [Int] = [
        256, 512, 768, 1024, 1536, 2048, 3072, 4096, 6144, maxPixelEdge
    ]

    init(archiveURL: URL, entryPath: String, pixelSize: CGSize, reader: ComicArchiveReader? = nil) {
        let width = pixelSize.width.isFinite && pixelSize.width > 0 ? pixelSize.width : 1
        let height = pixelSize.height.isFinite && pixelSize.height > 0 ? pixelSize.height : 1
        self.archiveURL = archiveURL
        self.entryPath = entryPath
        self.pageBounds = CGRect(x: 0, y: 0, width: width, height: height)
        self.reader = reader
        super.init()
        setBounds(pageBounds, for: .mediaBox)
        setBounds(pageBounds, for: .cropBox)
    }

    override func bounds(for box: PDFDisplayBox) -> CGRect {
        pageBounds
    }

    static func targetPixelBucket(requestedMaxEdge: CGFloat, sourceMaxEdge: CGFloat) -> Int {
        let maxEdgeLimit = CGFloat(maxPixelEdge)
        let clampedSource: CGFloat = (sourceMaxEdge.isFinite && sourceMaxEdge > 0)
            ? min(sourceMaxEdge, maxEdgeLimit)
            : 4096
        let nativeMax = min(max(1, Int(ceil(clampedSource))), maxPixelEdge)

        guard requestedMaxEdge.isFinite, requestedMaxEdge > 0 else {
            return min(nativeMax, 4096)
        }
        let clampedRequested = min(requestedMaxEdge, maxEdgeLimit)
        let target = min(max(1, Int(ceil(clampedRequested))), maxPixelEdge)
        let bucketed = pixelBuckets.first(where: { $0 >= target }) ?? maxPixelEdge
        return min(bucketed, nativeMax, maxPixelEdge)
    }

    override func draw(with box: PDFDisplayBox, to context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }

        let rect = bounds(for: box)
        context.setFillColor(CGColor(gray: 1.0, alpha: 1.0))
        context.fill(rect)

        let deviceRect = context.convertToDeviceSpace(rect)
        let requestedEdge = max(abs(deviceRect.width), abs(deviceRect.height))
        let sourceMaxEdge = max(rect.width, rect.height)
        let maxPixelSize = Self.targetPixelBucket(requestedMaxEdge: requestedEdge, sourceMaxEdge: sourceMaxEdge)

        guard let cgImage = loadCGImage(maxPixelSize: maxPixelSize, cacheKind: .reader) else {
            return
        }

        context.interpolationQuality = .high
        // PDF user space places the origin at bottom-left with +Y pointing upward,
        // matching CGContext.draw(_:in:). PageCurlRenderer also flips into PDF space before draw(with:to:).
        context.draw(cgImage, in: rect)
    }

    static func renderThumbnail(
        reader: ComicArchiveReader,
        entryPath: String,
        pageBounds: CGRect,
        targetSize: CGSize
    ) -> PlatformImage? {
        let drawSize = aspectFitSize(source: pageBounds.size, within: targetSize)
        let requestedPixels = max(drawSize.width, drawSize.height) * 2.0
        let maxPixelSize = targetPixelBucket(
            requestedMaxEdge: requestedPixels,
            sourceMaxEdge: max(pageBounds.width, pageBounds.height)
        )
        guard let decoded = reader.decodedImage(for: entryPath, maxPixelSize: maxPixelSize, cacheKind: .thumbnail) else {
            return nil
        }
        let cgImage = ComicArchiveReader.compositedOnWhiteBackground(decoded)
        #if os(iOS)
        let scale = max(1.0, CGFloat(cgImage.width) / max(drawSize.width, 1.0))
        return UIImage(cgImage: cgImage, scale: scale, orientation: .up)
        #elseif os(macOS)
        return NSImage(cgImage: cgImage, size: drawSize)
        #endif
    }

    #if os(iOS)
    override func thumbnail(of size: CGSize, for box: PDFDisplayBox) -> UIImage {
        let drawSize = aspectFitSize(within: size, for: box)
        let requestedPixels = max(drawSize.width, drawSize.height) * 2.0
        let maxPixelSize = Self.targetPixelBucket(
            requestedMaxEdge: requestedPixels,
            sourceMaxEdge: max(pageBounds.width, pageBounds.height)
        )
        guard let decoded = loadCGImage(maxPixelSize: maxPixelSize, cacheKind: .thumbnail) else {
            return UIImage()
        }
        let cgImage = ComicArchiveReader.compositedOnWhiteBackground(decoded)
        let scale = max(1.0, CGFloat(cgImage.width) / max(drawSize.width, 1.0))
        return UIImage(cgImage: cgImage, scale: scale, orientation: .up)
    }
    #elseif os(macOS)
    override func thumbnail(of size: CGSize, for box: PDFDisplayBox) -> NSImage {
        let drawSize = aspectFitSize(within: size, for: box)
        let requestedPixels = max(drawSize.width, drawSize.height) * 2.0
        let maxPixelSize = Self.targetPixelBucket(
            requestedMaxEdge: requestedPixels,
            sourceMaxEdge: max(pageBounds.width, pageBounds.height)
        )
        guard let decoded = loadCGImage(maxPixelSize: maxPixelSize, cacheKind: .thumbnail) else {
            return NSImage(size: drawSize)
        }
        let cgImage = ComicArchiveReader.compositedOnWhiteBackground(decoded)
        return NSImage(cgImage: cgImage, size: drawSize)
    }
    #endif

    private func aspectFitSize(within target: CGSize, for box: PDFDisplayBox) -> CGSize {
        Self.aspectFitSize(source: bounds(for: box).size, within: target)
    }

    private static func aspectFitSize(source: CGSize, within target: CGSize) -> CGSize {
        guard source.width > 0, source.height > 0, target.width > 0, target.height > 0 else {
            return CGSize(width: max(1, target.width), height: max(1, target.height))
        }
        let ratio = min(target.width / source.width, target.height / source.height)
        return CGSize(width: max(1, (source.width * ratio).rounded()), height: max(1, (source.height * ratio).rounded()))
    }

    private func loadCGImage(
        maxPixelSize: Int,
        cacheKind: ComicArchiveReader.ImageCacheKind = .reader
    ) -> CGImage? {
        if let reader {
            return reader.decodedImage(for: entryPath, maxPixelSize: maxPixelSize, cacheKind: cacheKind)
        }
        guard let archive = try? Archive(url: archiveURL, accessMode: .read) else {
            return nil
        }
        let matchedEntry: Entry? = archive[entryPath] ?? archive.first(where: { entry in
            entry.type == .file &&
            ComicArchiveDocument.decodeAndNormalizeEntryPath(
                ComicArchiveDocument.rawFileNameData(for: entry),
                isUTF8FlagSet: false
            ) == entryPath
        })
        guard let entry = matchedEntry,
              let data = try? ComicArchiveDocument.extractEntryData(entry: entry, in: archive)
        else {
            return nil
        }
        return ComicArchiveReader.downsampleImage(from: data, maxPixelSize: maxPixelSize)
    }
}

// MARK: - ComicArchiveDocument

final class ComicArchiveDocument: PDFDocument {
    static let supportedImageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "heic"
    ]

    private static let ignoredFileNames: Set<String> = [
        ".ds_store", "thumbs.db", "comicinfo.xml"
    ]

    let archiveURL: URL
    let reader: ComicArchiveReader

    struct ZIPCentralDirectoryEntryMetadata {
        let rawFileName: Data
        let isUTF8FlagSet: Bool
    }

    private enum HeaderProbeAbort: Error {
        case found(CGSize)
        case limitExceeded
        case nonImage
    }

    init(
        comicArchiveURL url: URL,
        maxEntryBytes: Int = ComicArchiveLimits.maxEntryUncompressedBytes,
        maxTotalBytes: UInt64 = ComicArchiveLimits.maxTotalUncompressedBytes,
        maxProbeBytes: Int = ComicArchiveLimits.maxProbeBytes
    ) throws {
        let centralDirectoryMetadata = try Self.inspectZIPHeadersWithMetadata(at: url)

        let archive: Archive
        do {
            archive = try Archive(url: url, accessMode: .read)
        } catch {
            throw ComicArchiveError.unreadable
        }

        let rawEntriesByPath = try Self.collectFileEntries(
            from: archive,
            centralDirectoryMetadata: centralDirectoryMetadata,
            maxTotalBytes: maxTotalBytes
        )

        let sortedPaths = Self.filterAndSort(paths: Array(rawEntriesByPath.keys))
        guard !sortedPaths.isEmpty else {
            throw ComicArchiveError.noImages
        }

        var validEntriesByPath: [String: Entry] = [:]
        var probedPages: [(path: String, size: CGSize)] = []
        validEntriesByPath.reserveCapacity(sortedPaths.count)
        probedPages.reserveCapacity(sortedPaths.count)

        var totalProbedBytes: UInt64 = 0
        for path in sortedPaths {
            guard let entry = rawEntriesByPath[path] else { continue }
            guard totalProbedBytes <= maxTotalBytes else {
                throw ComicArchiveError.sizeLimitExceeded
            }
            let remainingBudget = maxTotalBytes - totalProbedBytes
            let entryProbeCap = Int(min(UInt64(maxProbeBytes), remainingBudget))
            var probeOverflowedTotal = false

            let size: CGSize? = autoreleasepool {
                Self.probeImageSize(
                    entry: entry,
                    in: archive,
                    maxEntryBytes: maxEntryBytes,
                    maxProbeBytes: entryProbeCap,
                    onChunkRead: { chunkCount in
                        let (nextTotal, overflow) = totalProbedBytes.addingReportingOverflow(UInt64(chunkCount))
                        if overflow || nextTotal > maxTotalBytes {
                            totalProbedBytes = maxTotalBytes
                            probeOverflowedTotal = true
                        } else {
                            totalProbedBytes = nextTotal
                        }
                    }
                )
            }
            if probeOverflowedTotal {
                throw ComicArchiveError.sizeLimitExceeded
            }
            if let size {
                validEntriesByPath[path] = entry
                probedPages.append((path: path, size: size))
            }
        }

        guard !probedPages.isEmpty else {
            throw ComicArchiveError.noImages
        }

        self.archiveURL = url
        self.reader = ComicArchiveReader(
            archiveURL: url,
            archive: archive,
            entriesByPath: validEntriesByPath,
            maxEntryBytes: maxEntryBytes
        )

        super.init()

        for (index, item) in probedPages.enumerated() {
            let page = ComicImagePage(
                archiveURL: url,
                entryPath: item.path,
                pixelSize: item.size,
                reader: reader
            )
            insert(page, at: index)
        }
    }

    // MARK: - Filename Decoding & Path Normalization

    // Use dosJapanese (CP932) rather than CFStringEncodings.shiftJIS so ASCII 0x5C stays '\' instead of '¥'.
    private static let shiftJISEncoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosJapanese.rawValue))
    )
    private static let big5Encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue))
    )
    private static let gb18030Encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
    )
    private static let cp437Encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue))
    )

    private static func containsPUACharacters(_ string: String) -> Bool {
        string.unicodeScalars.contains { (0xE000...0xF8FF).contains($0.value) }
    }

    private static func containsHalfWidthKatakana(_ string: String) -> Bool {
        string.unicodeScalars.contains { (0xFF61...0xFF9F).contains($0.value) }
    }

    static func decodeEntryFileName(_ rawBytes: Data, isUTF8FlagSet: Bool) -> String {
        guard !rawBytes.isEmpty else { return "" }

        if isUTF8FlagSet, let utf8 = String(data: rawBytes, encoding: .utf8) {
            return utf8
        }

        if let utf8 = String(data: rawBytes, encoding: .utf8) {
            return utf8
        }

        var degradedShiftJISCandidate: String?
        for encoding in [shiftJISEncoding, big5Encoding, gb18030Encoding] {
            guard let decoded = String(data: rawBytes, encoding: encoding) else { continue }
            if encoding == shiftJISEncoding,
               containsHalfWidthKatakana(decoded) || containsPUACharacters(decoded) {
                if degradedShiftJISCandidate == nil {
                    degradedShiftJISCandidate = decoded
                }
                continue
            }
            if !containsPUACharacters(decoded) {
                return decoded
            }
        }

        if let degradedShiftJISCandidate {
            return degradedShiftJISCandidate
        }

        if let cp437 = String(data: rawBytes, encoding: cp437Encoding) {
            return cp437
        }

        return String(decoding: rawBytes, as: UTF8.self)
    }

    static func normalizeEntryPath(_ decodedPath: String) -> String {
        decodedPath.replacingOccurrences(of: "\\", with: "/")
    }

    static func decodeAndNormalizeEntryPath(_ rawBytes: Data, isUTF8FlagSet: Bool) -> String {
        normalizeEntryPath(decodeEntryFileName(rawBytes, isUTF8FlagSet: isUTF8FlagSet))
    }

    static func rawFileNameData(for entry: Entry) -> Data {
        if let latin1Data = entry.path(using: .isoLatin1).data(using: .isoLatin1), !latin1Data.isEmpty {
            return latin1Data
        }
        return Data(entry.path.utf8)
    }

    private static func collectFileEntries(
        from archive: Archive,
        centralDirectoryMetadata: [ZIPCentralDirectoryEntryMetadata],
        maxTotalBytes: UInt64
    ) throws -> [String: Entry] {
        var utf8FlagByRawName: [Data: Bool] = [:]
        utf8FlagByRawName.reserveCapacity(centralDirectoryMetadata.count)
        for item in centralDirectoryMetadata {
            utf8FlagByRawName[item.rawFileName] = item.isUTF8FlagSet
        }

        var entriesByPath: [String: Entry] = [:]
        var totalDeclaredBytes: UInt64 = 0

        for (index, entry) in archive.enumerated() {
            let rawName = rawFileNameData(for: entry)
            let isUTF8FlagSet: Bool
            if centralDirectoryMetadata.indices.contains(index),
               centralDirectoryMetadata[index].rawFileName == rawName {
                isUTF8FlagSet = centralDirectoryMetadata[index].isUTF8FlagSet
            } else {
                isUTF8FlagSet = utf8FlagByRawName[rawName] ?? false
            }

            let decodedPath = decodeAndNormalizeEntryPath(rawName, isUTF8FlagSet: isUTF8FlagSet)
            guard entry.type == .file, entry.uncompressedSize > 0 else { continue }

            let (nextTotal, overflow) = totalDeclaredBytes.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow, nextTotal <= maxTotalBytes else {
                throw ComicArchiveError.sizeLimitExceeded
            }
            totalDeclaredBytes = nextTotal

            entriesByPath[decodedPath] = entry
        }

        return entriesByPath
    }

    static func extractEntryData(
        entry: Entry,
        in archive: Archive,
        maxEntryBytes: Int = ComicArchiveLimits.maxEntryUncompressedBytes,
        maxReserveBytes: Int = ComicArchiveLimits.maxReserveCapacityBytes
    ) throws -> Data {
        guard maxEntryBytes > 0, entry.uncompressedSize <= UInt64(maxEntryBytes) else {
            throw ComicArchiveError.sizeLimitExceeded
        }

        var data = Data()
        let reserveBytes = ComicArchiveLimits.safeReserveCapacity(
            uncompressedSize: entry.uncompressedSize,
            maxReserveBytes: min(maxReserveBytes, maxEntryBytes)
        )
        if reserveBytes > 0 {
            data.reserveCapacity(reserveBytes)
        }

        _ = try archive.extract(entry, consumer: { chunk in
            let (nextCount, overflow) = data.count.addingReportingOverflow(chunk.count)
            guard !overflow, nextCount <= maxEntryBytes else {
                throw ComicArchiveError.sizeLimitExceeded
            }
            data.append(chunk)
        })
        return data
    }

    // MARK: - Pure Filtering & Natural Sorting

    static func shouldInclude(path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasSuffix("/"), !trimmed.hasSuffix("\\") else {
            return false
        }

        let normalized = normalizeEntryPath(trimmed)
        let components = normalized.split(separator: "/", omittingEmptySubsequences: true)
        guard let fileNameSub = components.last else { return false }

        if components.contains(where: { $0 == "__MACOSX" }) {
            return false
        }

        let fileName = String(fileNameSub)
        if fileName.hasPrefix("._") {
            return false
        }
        if ignoredFileNames.contains(fileName.lowercased()) {
            return false
        }

        let ext = (fileName as NSString).pathExtension.lowercased()
        return supportedImageExtensions.contains(ext)
    }

    static func filterAndSort(paths: [String]) -> [String] {
        paths
            .filter { shouldInclude(path: $0) }
            .sorted { lhs, rhs in
                let order = lhs.localizedStandardCompare(rhs)
                if order == .orderedSame {
                    return lhs < rhs
                }
                return order == .orderedAscending
            }
    }

    // MARK: - Library Thumbnail Helper

    static func thumbnail(at url: URL, pageIndex: Int, size: CGSize) -> PlatformImage? {
        guard let centralDirectoryMetadata = try? inspectZIPHeadersWithMetadata(at: url),
              let archive = try? Archive(url: url, accessMode: .read),
              let entriesByPath = try? collectFileEntries(
                  from: archive,
                  centralDirectoryMetadata: centralDirectoryMetadata,
                  maxTotalBytes: ComicArchiveLimits.maxTotalUncompressedBytes
              )
        else {
            return nil
        }

        let sortedPaths = filterAndSort(paths: Array(entriesByPath.keys))
        guard !sortedPaths.isEmpty else { return nil }

        let safeIndex = sortedPaths.indices.contains(pageIndex) ? pageIndex : 0
        var candidateIndices = [safeIndex]
        if safeIndex != 0 {
            candidateIndices.append(0)
        }
        for idx in sortedPaths.indices where idx != safeIndex && idx != 0 {
            candidateIndices.append(idx)
            if candidateIndices.count >= 5 { break }
        }

        let requestedPixels = max(size.width, size.height) * 2.0
        let maxPixelSize = ComicImagePage.targetPixelBucket(
            requestedMaxEdge: requestedPixels,
            sourceMaxEdge: CGFloat(ComicImagePage.maxPixelEdge)
        )

        for idx in candidateIndices {
            guard let entry = entriesByPath[sortedPaths[idx]] else { continue }
            guard let data = try? extractEntryData(entry: entry, in: archive) else {
                continue
            }
            guard let decoded = ComicArchiveReader.downsampleImage(from: data, maxPixelSize: maxPixelSize) else {
                continue
            }
            let cgImage = ComicArchiveReader.compositedOnWhiteBackground(decoded)
            #if os(iOS)
            let scale = max(1.0, CGFloat(cgImage.width) / max(size.width, 1.0))
            return UIImage(cgImage: cgImage, scale: scale, orientation: .up)
            #elseif os(macOS)
            let imageSize = cgImageSizeInPoints(cgImage: cgImage, target: size)
            return NSImage(cgImage: cgImage, size: imageSize)
            #endif
        }

        return nil
    }

    private static func cgImageSizeInPoints(cgImage: CGImage, target: CGSize) -> CGSize {
        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        guard w > 0, h > 0, target.width > 0, target.height > 0 else {
            return CGSize(width: max(1, target.width), height: max(1, target.height))
        }
        let ratio = min(target.width / w, target.height / h)
        return CGSize(width: max(1, (w * ratio).rounded()), height: max(1, (h * ratio).rounded()))
    }

    // MARK: - ImageIO Header Probing

    static func probeImageSize(
        entry: Entry,
        in archive: Archive,
        maxEntryBytes: Int = ComicArchiveLimits.maxEntryUncompressedBytes,
        maxProbeBytes: Int = ComicArchiveLimits.maxProbeBytes,
        onChunkRead: ((Int) -> Void)? = nil
    ) -> CGSize? {
        guard maxEntryBytes > 0,
              maxProbeBytes > 0,
              entry.uncompressedSize <= UInt64(maxEntryBytes)
        else {
            return nil
        }

        let source = CGImageSourceCreateIncremental(nil)
        var accumulated = Data()
        let reserveBytes = ComicArchiveLimits.safeReserveCapacity(
            uncompressedSize: entry.uncompressedSize,
            maxReserveBytes: min(64 * 1024, maxProbeBytes)
        )
        if reserveBytes > 0 {
            accumulated.reserveCapacity(reserveBytes)
        }

        do {
            _ = try archive.extract(entry, consumer: { chunk in
                onChunkRead?(chunk.count)
                let remaining = maxProbeBytes - accumulated.count
                guard remaining > 0 else {
                    throw HeaderProbeAbort.limitExceeded
                }

                if chunk.count <= remaining {
                    accumulated.append(chunk)
                } else {
                    accumulated.append(chunk.prefix(remaining))
                }

                CGImageSourceUpdateData(source, accumulated as CFData, false)
                if accumulated.count >= 24, let size = readImageDimensions(from: source) {
                    throw HeaderProbeAbort.found(size)
                }

                if accumulated.count >= ComicArchiveLimits.nonImageBailMinBytes {
                    let status = CGImageSourceGetStatus(source)
                    if status == .statusUnknownType || status == .statusInvalidData || CGImageSourceGetType(source) == nil {
                        throw HeaderProbeAbort.nonImage
                    }
                }

                if accumulated.count >= maxProbeBytes {
                    throw HeaderProbeAbort.limitExceeded
                }
            })
        } catch HeaderProbeAbort.found(let size) {
            return size
        } catch HeaderProbeAbort.limitExceeded, HeaderProbeAbort.nonImage {
            return nil
        } catch {
            return nil
        }

        guard !accumulated.isEmpty else { return nil }
        CGImageSourceUpdateData(source, accumulated as CFData, true)
        return readImageDimensions(from: source)
    }

    private static func readImageDimensions(from source: CGImageSource) -> CGSize? {
        guard CGImageSourceGetType(source) != nil,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let rawHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              rawWidth > 0, rawHeight > 0
        else {
            return nil
        }

        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if (5...8).contains(orientation) {
            return CGSize(width: rawHeight, height: rawWidth)
        }
        return CGSize(width: rawWidth, height: rawHeight)
    }

    // MARK: - ZIP Header Inspection (Encryption & Multi-Volume Detection)

    static func isMultiVolumeFileName(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        let ext = (lower as NSString).pathExtension
        if ext.hasPrefix("z"), ext.count >= 3, ext.dropFirst().allSatisfy(\.isNumber) {
            return true
        }
        if (lower.contains(".cbz.") || lower.contains(".zip.")),
           ext.count >= 3, ext.allSatisfy(\.isNumber) {
            return true
        }
        return false
    }

    static func checkedEndOffset(offset: UInt64, length: UInt64, fileSize: UInt64) -> UInt64? {
        let (end, overflow) = offset.addingReportingOverflow(length)
        guard !overflow, end <= fileSize else {
            return nil
        }
        return end
    }

    static func inspectZIPHeaders(at url: URL) throws {
        _ = try inspectZIPHeadersWithMetadata(at: url)
    }

    static func inspectZIPHeadersWithMetadata(at url: URL) throws -> [ZIPCentralDirectoryEntryMetadata] {
        if isMultiVolumeFileName(url.lastPathComponent) {
            throw ComicArchiveError.multiVolume
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw ComicArchiveError.unreadable
        }
        defer { try? handle.close() }

        let fileSize: UInt64
        do {
            fileSize = try handle.seekToEnd()
        } catch {
            throw ComicArchiveError.unreadable
        }

        guard fileSize >= 22 else {
            throw ComicArchiveError.unreadable
        }

        if let head = readBytes(from: handle, offset: 0, count: 10), head.count >= 8 {
            // Spanned/split archive signature PK\x07\x08 at offset 0.
            if head[0] == 0x50, head[1] == 0x4B, head[2] == 0x07, head[3] == 0x08 {
                throw ComicArchiveError.multiVolume
            }
            // Local file header PK\x03\x04: bit 0 of general purpose flag (offset 6) indicates encryption.
            if head[0] == 0x50, head[1] == 0x4B, head[2] == 0x03, head[3] == 0x04 {
                let flags = readUInt16LE(head, at: 6)
                if (flags & 0x0001) != 0 {
                    throw ComicArchiveError.encrypted
                }
            }
        }

        // Locate End of Central Directory (EOCD) in the last 65,557 bytes (22-byte header + 65,535 max comment).
        let maxTail = min(fileSize, UInt64(65_557))
        let tailOffset = fileSize - maxTail
        guard let tail = readBytes(from: handle, offset: tailOffset, count: Int(maxTail)),
              tail.count >= 22
        else {
            throw ComicArchiveError.unreadable
        }

        var eocdTailIndex: Int?
        var cursor = tail.count - 22
        while cursor >= 0 {
            if tail[cursor] == 0x50,
               tail[cursor + 1] == 0x4B,
               tail[cursor + 2] == 0x05,
               tail[cursor + 3] == 0x06 {
                let commentLen = Int(readUInt16LE(tail, at: cursor + 20))
                if cursor + 22 + commentLen == tail.count {
                    eocdTailIndex = cursor
                    break
                }
            }
            if cursor == 0 { break }
            cursor -= 1
        }

        guard let eocdIdx = eocdTailIndex else {
            throw ComicArchiveError.unreadable
        }

        let eocdFileOffset = tailOffset + UInt64(eocdIdx)
        let eocdDiskNumber = readUInt16LE(tail, at: eocdIdx + 4)
        let eocdCDStartDisk = readUInt16LE(tail, at: eocdIdx + 6)
        let eocdDiskEntries = readUInt16LE(tail, at: eocdIdx + 8)
        let eocdTotalEntries = readUInt16LE(tail, at: eocdIdx + 10)
        let eocdCDSize = UInt64(readUInt32LE(tail, at: eocdIdx + 12))
        let eocdCDOffset = UInt64(readUInt32LE(tail, at: eocdIdx + 16))

        if eocdDiskNumber != 0xFFFF, eocdDiskNumber != 0 {
            throw ComicArchiveError.multiVolume
        }
        if eocdCDStartDisk != 0xFFFF, eocdCDStartDisk != 0 {
            throw ComicArchiveError.multiVolume
        }
        if eocdDiskEntries != 0xFFFF, eocdTotalEntries != 0xFFFF, eocdDiskEntries != eocdTotalEntries {
            throw ComicArchiveError.multiVolume
        }

        var cdOffset = eocdCDOffset
        var cdSize = eocdCDSize
        let needsZIP64 = eocdDiskNumber == 0xFFFF
            || eocdCDStartDisk == 0xFFFF
            || eocdDiskEntries == 0xFFFF
            || eocdTotalEntries == 0xFFFF
            || eocdCDSize == 0xFFFFFFFF
            || eocdCDOffset == 0xFFFFFFFF
        var resolvedZIP64EOCD = false

        // Check ZIP64 EOCD Locator if sentinel values are present or locator exists before EOCD.
        if eocdFileOffset >= 20,
           let locator = readBytes(from: handle, offset: eocdFileOffset - 20, count: 20),
           locator.count == 20,
           locator[0] == 0x50, locator[1] == 0x4B, locator[2] == 0x06, locator[3] == 0x07 {
            let zip64DiskWithEOCD = readUInt32LE(locator, at: 4)
            let zip64EOCDOffset = readUInt64LE(locator, at: 8)
            let zip64TotalDisks = readUInt32LE(locator, at: 16)
            if zip64TotalDisks > 1 || zip64DiskWithEOCD != 0 {
                throw ComicArchiveError.multiVolume
            }
            guard checkedEndOffset(offset: zip64EOCDOffset, length: 56, fileSize: fileSize) != nil,
                  let z64 = readBytes(from: handle, offset: zip64EOCDOffset, count: 56),
                  z64.count == 56,
                  z64[0] == 0x50, z64[1] == 0x4B, z64[2] == 0x06, z64[3] == 0x06
            else {
                throw ComicArchiveError.unreadable
            }

            let z64RemainingSize = readUInt64LE(z64, at: 4)
            let (z64RecordTotal, recordOverflow) = z64RemainingSize.addingReportingOverflow(12)
            guard !recordOverflow,
                  z64RemainingSize >= 44,
                  checkedEndOffset(offset: zip64EOCDOffset, length: z64RecordTotal, fileSize: fileSize) != nil
            else {
                throw ComicArchiveError.unreadable
            }

            let z64Disk = readUInt32LE(z64, at: 16)
            let z64CDDisk = readUInt32LE(z64, at: 20)
            let z64DiskEntries = readUInt64LE(z64, at: 24)
            let z64TotalEntries = readUInt64LE(z64, at: 32)
            if z64Disk != 0 || z64CDDisk != 0 || z64DiskEntries != z64TotalEntries {
                throw ComicArchiveError.multiVolume
            }
            cdSize = readUInt64LE(z64, at: 40)
            cdOffset = readUInt64LE(z64, at: 48)
            resolvedZIP64EOCD = true
        }

        if needsZIP64 && !resolvedZIP64EOCD {
            throw ComicArchiveError.unreadable
        }

        let maxCentralDirBytes: UInt64 = 64 * 1024 * 1024
        guard checkedEndOffset(offset: cdOffset, length: cdSize, fileSize: fileSize) != nil,
              cdSize <= maxCentralDirBytes
        else {
            throw ComicArchiveError.unreadable
        }

        guard cdSize > 0,
              let cdData = readBytes(from: handle, offset: cdOffset, count: Int(cdSize)),
              cdData.count == Int(cdSize)
        else {
            throw ComicArchiveError.unreadable
        }

        var centralDirectoryMetadata: [ZIPCentralDirectoryEntryMetadata] = []
        var pos = 0
        var localHeadersChecked = 0
        while pos + 46 <= cdData.count {
            guard cdData[pos] == 0x50,
                  cdData[pos + 1] == 0x4B,
                  cdData[pos + 2] == 0x01,
                  cdData[pos + 3] == 0x02
            else {
                throw ComicArchiveError.unreadable
            }

            let flags = readUInt16LE(cdData, at: pos + 8)
            if (flags & 0x0001) != 0 {
                throw ComicArchiveError.encrypted
            }

            let diskNumberStart = readUInt16LE(cdData, at: pos + 34)
            if diskNumberStart != 0, diskNumberStart != 0xFFFF {
                throw ComicArchiveError.multiVolume
            }

            let localHeaderOffset32 = readUInt32LE(cdData, at: pos + 42)
            if localHeaderOffset32 != 0xFFFFFFFF, localHeadersChecked < 2048 {
                let localOffset = UInt64(localHeaderOffset32)
                if checkedEndOffset(offset: localOffset, length: 30, fileSize: fileSize) != nil,
                   let localHeader = readBytes(from: handle, offset: localOffset, count: 30),
                   localHeader.count == 30,
                   localHeader[0] == 0x50, localHeader[1] == 0x4B,
                   localHeader[2] == 0x03, localHeader[3] == 0x04 {
                    let localFlags = readUInt16LE(localHeader, at: 6)
                    if (localFlags & 0x0001) != 0 {
                        throw ComicArchiveError.encrypted
                    }
                }
                localHeadersChecked += 1
            }

            let fileNameLen = Int(readUInt16LE(cdData, at: pos + 28))
            let extraLen = Int(readUInt16LE(cdData, at: pos + 30))
            let commentLen = Int(readUInt16LE(cdData, at: pos + 32))
            let recordSize = 46 + fileNameLen + extraLen + commentLen
            guard recordSize >= 46, pos + recordSize <= cdData.count else {
                throw ComicArchiveError.unreadable
            }

            let rawFileName = Data(cdData[(pos + 46)..<(pos + 46 + fileNameLen)])
            centralDirectoryMetadata.append(
                ZIPCentralDirectoryEntryMetadata(
                    rawFileName: rawFileName,
                    isUTF8FlagSet: (flags & 0x0800) != 0
                )
            )
            pos += recordSize
        }

        return centralDirectoryMetadata
    }

    private static func readBytes(from handle: FileHandle, offset: UInt64, count: Int) -> [UInt8]? {
        guard count >= 0 else { return nil }
        if count == 0 { return [] }
        do {
            try handle.seek(toOffset: offset)
            var buffer: [UInt8] = []
            buffer.reserveCapacity(count)
            while buffer.count < count {
                let remaining = count - buffer.count
                guard let chunk = try handle.read(upToCount: remaining), !chunk.isEmpty else {
                    break
                }
                buffer.append(contentsOf: chunk)
            }
            return buffer
        } catch {
            return nil
        }
    }

    private static func readUInt16LE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func readUInt64LE(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 {
            value |= UInt64(bytes[offset + index]) << (index * 8)
        }
        return value
    }

    // MARK: - Fallback Materialized PDF Cache

    static func cachedPDFURL(for cbzURL: URL) throws -> URL {
        guard let contentHash = BookIdentity.contentHashID(for: cbzURL),
              let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else {
            throw ComicArchiveError.unreadable
        }
        let directory = cachesDir.appendingPathComponent("ComicPDF", isDirectory: true)
        return directory.appendingPathComponent("\(contentHash).pdf")
    }

    static func materializeCachedPDF(from cbzURL: URL) throws -> URL {
        let centralDirectoryMetadata = try inspectZIPHeadersWithMetadata(at: cbzURL)

        let destinationURL = try cachedPDFURL(for: cbzURL)
        let fm = FileManager.default

        if fm.fileExists(atPath: destinationURL.path) {
            if let existing = PDFDocument(url: destinationURL), existing.pageCount > 0 {
                return destinationURL
            }
            try? fm.removeItem(at: destinationURL)
        }

        let archive: Archive
        do {
            archive = try Archive(url: cbzURL, accessMode: .read)
        } catch {
            throw ComicArchiveError.unreadable
        }

        let entriesByPath = try collectFileEntries(
            from: archive,
            centralDirectoryMetadata: centralDirectoryMetadata,
            maxTotalBytes: ComicArchiveLimits.maxTotalUncompressedBytes
        )

        let sortedPaths = filterAndSort(paths: Array(entriesByPath.keys))
        guard !sortedPaths.isEmpty else {
            throw ComicArchiveError.noImages
        }

        let cacheDirectory = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        let tempURL = cacheDirectory.appendingPathComponent(
            "\(destinationURL.deletingPathExtension().lastPathComponent).\(UUID().uuidString).tmp.pdf"
        )
        defer { try? fm.removeItem(at: tempURL) }

        guard let pdfContext = CGContext(tempURL as CFURL, mediaBox: nil, nil) else {
            throw ComicArchiveError.unreadable
        }

        var writtenPages = 0
        var cumulativeExtractedBytes: UInt64 = 0

        for path in sortedPaths {
            guard let entry = entriesByPath[path] else { continue }
            guard cumulativeExtractedBytes < ComicArchiveLimits.maxTotalUncompressedBytes else {
                throw ComicArchiveError.sizeLimitExceeded
            }
            let remainingBudget = ComicArchiveLimits.maxTotalUncompressedBytes - cumulativeExtractedBytes
            let entryBudget = Int(min(UInt64(ComicArchiveLimits.maxEntryUncompressedBytes), remainingBudget))
            var hitSizeLimit = false

            autoreleasepool {
                let data: Data
                do {
                    data = try extractEntryData(entry: entry, in: archive, maxEntryBytes: entryBudget)
                } catch ComicArchiveError.sizeLimitExceeded {
                    hitSizeLimit = true
                    return
                } catch {
                    return
                }

                let (nextTotal, overflow) = cumulativeExtractedBytes.addingReportingOverflow(UInt64(data.count))
                if overflow || nextTotal > ComicArchiveLimits.maxTotalUncompressedBytes {
                    hitSizeLimit = true
                    return
                }
                cumulativeExtractedBytes = nextTotal

                let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
                guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
                      let size = readImageDimensions(from: source)
                else {
                    return
                }

                let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
                let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1

                let cgImage: CGImage?
                if orientation == 1 {
                    cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
                } else {
                    let thumbOptions: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: max(1, Int(ceil(max(size.width, size.height))))
                    ]
                    cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
                }

                guard let image = cgImage else { return }

                var mediaBox = CGRect(origin: .zero, size: size)
                let boxData = NSData(bytes: &mediaBox, length: MemoryLayout<CGRect>.size)
                let pageInfo: [CFString: Any] = [
                    kCGPDFContextMediaBox: boxData
                ]

                pdfContext.beginPDFPage(pageInfo as CFDictionary)
                pdfContext.setFillColor(CGColor(gray: 1.0, alpha: 1.0))
                pdfContext.fill(mediaBox)
                pdfContext.interpolationQuality = .high
                pdfContext.draw(image, in: mediaBox)
                pdfContext.endPDFPage()
                writtenPages += 1
            }

            if hitSizeLimit {
                throw ComicArchiveError.sizeLimitExceeded
            }
        }

        pdfContext.closePDF()

        guard writtenPages > 0 else {
            throw ComicArchiveError.noImages
        }

        if fm.fileExists(atPath: destinationURL.path) {
            if let existing = PDFDocument(url: destinationURL), existing.pageCount > 0 {
                return destinationURL
            }
            try? fm.removeItem(at: destinationURL)
        }

        do {
            try fm.moveItem(at: tempURL, to: destinationURL)
        } catch {
            if fm.fileExists(atPath: destinationURL.path),
               let existing = PDFDocument(url: destinationURL), existing.pageCount > 0 {
                return destinationURL
            }
            throw error
        }

        return destinationURL
    }

    static func loadViaCachedPDF(from cbzURL: URL) throws -> PDFDocument {
        let cachedURL = try materializeCachedPDF(from: cbzURL)
        guard let document = PDFDocument(url: cachedURL), document.pageCount > 0 else {
            throw ComicArchiveError.unreadable
        }
        return document
    }
}
