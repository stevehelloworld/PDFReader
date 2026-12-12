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
}

enum ComicFileFormat {
    static func isCBZ(url: URL) -> Bool {
        if url.pathExtension.lowercased() == "cbz" {
            return true
        }
        if let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
           contentType.conforms(to: .cbz) {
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
            return contentType.conforms(to: .pdf) || contentType.conforms(to: .cbz)
        }
        return false
    }
}

// MARK: - Errors

enum ComicArchiveError: LocalizedError, Equatable {
    case encrypted
    case multiVolume
    case noImages
    case unreadable

    var errorDescription: String? {
        switch self {
        case .encrypted:
            return String(localized: "此 CBZ 檔案已加密或受密碼保護，無法開啟")
        case .multiVolume:
            return String(localized: "不支援分卷壓縮的 CBZ 檔案")
        case .noImages:
            return String(localized: "此 CBZ 檔案中沒有可顯示的圖片")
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

    let archiveURL: URL
    private let lock = NSLock()
    private var archive: Archive?
    private let entriesByPath: [String: Entry]
    private let imageCache = NSCache<NSString, CachedCGImage>()

    init(archiveURL: URL, archive: Archive, entriesByPath: [String: Entry]) {
        self.archiveURL = archiveURL
        self.archive = archive
        self.entriesByPath = entriesByPath
        imageCache.countLimit = 40
        #if os(iOS)
        imageCache.totalCostLimit = 128 * 1024 * 1024
        #else
        imageCache.totalCostLimit = 256 * 1024 * 1024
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

        var data = Data()
        if entry.uncompressedSize > 0, entry.uncompressedSize <= UInt64(Int.max / 4) {
            data.reserveCapacity(Int(entry.uncompressedSize))
        }
        _ = try activeArchive.extract(entry, consumer: { chunk in
            data.append(chunk)
        })
        return data
    }

    func decodedImage(for entryPath: String, maxPixelSize: Int) -> CGImage? {
        let clampedPixels = max(1, maxPixelSize)
        let cacheKey = "\(entryPath)#\(clampedPixels)" as NSString
        if let cached = imageCache.object(forKey: cacheKey) {
            return cached.image
        }

        guard let data = try? extractData(for: entryPath),
              let cgImage = Self.downsampleImage(from: data, maxPixelSize: clampedPixels)
        else {
            return nil
        }

        let cost = max(1, cgImage.bytesPerRow * cgImage.height)
        imageCache.setObject(CachedCGImage(cgImage), forKey: cacheKey, cost: cost)
        return cgImage
    }

    static func downsampleImage(from data: Data, maxPixelSize: Int) -> CGImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize)
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
    }
}

// MARK: - Lazy Image PDFPage

final class ComicImagePage: PDFPage {
    let archiveURL: URL
    let entryPath: String

    private let pageBounds: CGRect
    private let reader: ComicArchiveReader?

    private static let pixelBuckets: [Int] = [
        256, 512, 768, 1024, 1536, 2048, 3072, 4096, 6144, 8192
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
        let nativeMax = max(1, Int(ceil(sourceMaxEdge.isFinite && sourceMaxEdge > 0 ? sourceMaxEdge : 4096)))
        guard requestedMaxEdge.isFinite, requestedMaxEdge > 0 else {
            return min(nativeMax, 4096)
        }
        let target = Int(ceil(requestedMaxEdge))
        let bucketed = pixelBuckets.first(where: { $0 >= target }) ?? target
        return min(bucketed, nativeMax)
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

        guard let cgImage = loadCGImage(maxPixelSize: maxPixelSize) else {
            return
        }

        context.interpolationQuality = .high
        // PDF user space places the origin at bottom-left with +Y pointing upward,
        // matching CGContext.draw(_:in:). PageCurlRenderer also flips into PDF space before draw(with:to:).
        context.draw(cgImage, in: rect)
    }

    #if os(iOS)
    override func thumbnail(of size: CGSize, for box: PDFDisplayBox) -> UIImage {
        let drawSize = aspectFitSize(within: size, for: box)
        let requestedPixels = max(drawSize.width, drawSize.height) * 2.0
        let maxPixelSize = Self.targetPixelBucket(
            requestedMaxEdge: requestedPixels,
            sourceMaxEdge: max(pageBounds.width, pageBounds.height)
        )
        guard let cgImage = loadCGImage(maxPixelSize: maxPixelSize) else {
            return UIImage()
        }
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
        guard let cgImage = loadCGImage(maxPixelSize: maxPixelSize) else {
            return NSImage(size: drawSize)
        }
        return NSImage(cgImage: cgImage, size: drawSize)
    }
    #endif

    private func aspectFitSize(within target: CGSize, for box: PDFDisplayBox) -> CGSize {
        let source = bounds(for: box).size
        guard source.width > 0, source.height > 0, target.width > 0, target.height > 0 else {
            return CGSize(width: max(1, target.width), height: max(1, target.height))
        }
        let ratio = min(target.width / source.width, target.height / source.height)
        return CGSize(width: max(1, (source.width * ratio).rounded()), height: max(1, (source.height * ratio).rounded()))
    }

    private func loadCGImage(maxPixelSize: Int) -> CGImage? {
        if let reader {
            return reader.decodedImage(for: entryPath, maxPixelSize: maxPixelSize)
        }
        guard let archive = try? Archive(url: archiveURL, accessMode: .read),
              let entry = archive[entryPath]
        else {
            return nil
        }
        var data = Data()
        do {
            _ = try archive.extract(entry, consumer: { chunk in
                data.append(chunk)
            })
        } catch {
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

    private enum HeaderProbeAbort: Error {
        case found(CGSize)
    }

    init(comicArchiveURL url: URL) throws {
        try Self.inspectZIPHeaders(at: url)

        let archive: Archive
        do {
            archive = try Archive(url: url, accessMode: .read)
        } catch {
            throw ComicArchiveError.unreadable
        }

        var rawEntriesByPath: [String: Entry] = [:]
        for entry in archive {
            guard entry.type == .file, entry.uncompressedSize > 0 else { continue }
            rawEntriesByPath[entry.path] = entry
        }

        let sortedPaths = Self.filterAndSort(paths: Array(rawEntriesByPath.keys))
        guard !sortedPaths.isEmpty else {
            throw ComicArchiveError.noImages
        }

        var validEntriesByPath: [String: Entry] = [:]
        var probedPages: [(path: String, size: CGSize)] = []
        validEntriesByPath.reserveCapacity(sortedPaths.count)
        probedPages.reserveCapacity(sortedPaths.count)

        for path in sortedPaths {
            guard let entry = rawEntriesByPath[path] else { continue }
            let size: CGSize? = autoreleasepool {
                Self.probeImageSize(entry: entry, in: archive)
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
            entriesByPath: validEntriesByPath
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

    // MARK: - Pure Filtering & Natural Sorting

    static func shouldInclude(path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasSuffix("/"), !trimmed.hasSuffix("\\") else {
            return false
        }

        let normalized = trimmed.replacingOccurrences(of: "\\", with: "/")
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
        guard (try? inspectZIPHeaders(at: url)) != nil,
              let archive = try? Archive(url: url, accessMode: .read)
        else {
            return nil
        }

        var entriesByPath: [String: Entry] = [:]
        for entry in archive where entry.type == .file && entry.uncompressedSize > 0 {
            entriesByPath[entry.path] = entry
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

        let maxPixelSize = max(1, Int(ceil(max(size.width, size.height) * 2.0)))

        for idx in candidateIndices {
            guard let entry = entriesByPath[sortedPaths[idx]] else { continue }
            var data = Data()
            do {
                _ = try archive.extract(entry, consumer: { chunk in
                    data.append(chunk)
                })
            } catch {
                continue
            }
            guard let cgImage = ComicArchiveReader.downsampleImage(from: data, maxPixelSize: maxPixelSize) else {
                continue
            }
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

    private static func probeImageSize(entry: Entry, in archive: Archive) -> CGSize? {
        let source = CGImageSourceCreateIncremental(nil)
        var accumulated = Data()
        if entry.uncompressedSize > 0, entry.uncompressedSize <= 64 * 1024 {
            accumulated.reserveCapacity(Int(entry.uncompressedSize))
        }

        do {
            _ = try archive.extract(entry, consumer: { chunk in
                accumulated.append(chunk)
                CGImageSourceUpdateData(source, accumulated as CFData, false)
                if accumulated.count >= 24, let size = readImageDimensions(from: source) {
                    throw HeaderProbeAbort.found(size)
                }
            })
        } catch HeaderProbeAbort.found(let size) {
            return size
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

    static func inspectZIPHeaders(at url: URL) throws {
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
            if zip64EOCDOffset + 56 <= fileSize,
               let z64 = readBytes(from: handle, offset: zip64EOCDOffset, count: 56),
               z64.count == 56,
               z64[0] == 0x50, z64[1] == 0x4B, z64[2] == 0x06, z64[3] == 0x06 {
                let z64Disk = readUInt32LE(z64, at: 16)
                let z64CDDisk = readUInt32LE(z64, at: 20)
                let z64DiskEntries = readUInt64LE(z64, at: 24)
                let z64TotalEntries = readUInt64LE(z64, at: 32)
                if z64Disk != 0 || z64CDDisk != 0 || z64DiskEntries != z64TotalEntries {
                    throw ComicArchiveError.multiVolume
                }
                cdSize = readUInt64LE(z64, at: 40)
                cdOffset = readUInt64LE(z64, at: 48)
            }
        }

        let maxCentralDirBytes: UInt64 = 64 * 1024 * 1024
        let (cdEnd, overflow) = cdOffset.addingReportingOverflow(cdSize)
        guard !overflow, cdEnd <= fileSize, cdSize <= maxCentralDirBytes else {
            throw ComicArchiveError.unreadable
        }

        guard cdSize > 0,
              let cdData = readBytes(from: handle, offset: cdOffset, count: Int(cdSize)),
              cdData.count == Int(cdSize)
        else {
            throw ComicArchiveError.unreadable
        }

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
                if localOffset + 30 <= fileSize,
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
            pos += recordSize
        }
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
        try inspectZIPHeaders(at: cbzURL)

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

        var entriesByPath: [String: Entry] = [:]
        for entry in archive where entry.type == .file && entry.uncompressedSize > 0 {
            entriesByPath[entry.path] = entry
        }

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

        for path in sortedPaths {
            guard let entry = entriesByPath[path] else { continue }
            autoreleasepool {
                var data = Data()
                do {
                    _ = try archive.extract(entry, consumer: { chunk in
                        data.append(chunk)
                    })
                } catch {
                    return
                }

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
