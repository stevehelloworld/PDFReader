import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers
import ZIPFoundation
@testable import PDFViewer

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct ComicArchiveTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ComicArchiveTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makePNGData(
        width: Int,
        height: Int,
        red: CGFloat,
        green: CGFloat,
        blue: CGFloat
    ) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw ComicArchiveError.unreadable
        }

        context.setFillColor(red: red, green: green, blue: blue, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        guard let cgImage = context.makeImage() else {
            throw ComicArchiveError.unreadable
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw ComicArchiveError.unreadable
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ComicArchiveError.unreadable
        }
        return output as Data
    }

    private func makeTransparentPNGData(
        width: Int,
        height: Int,
        inset: Int,
        red: CGFloat,
        green: CGFloat,
        blue: CGFloat
    ) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw ComicArchiveError.unreadable
        }

        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: red, green: green, blue: blue, alpha: 1.0)
        context.fill(
            CGRect(
                x: inset,
                y: inset,
                width: max(1, width - inset * 2),
                height: max(1, height - inset * 2)
            )
        )

        guard let cgImage = context.makeImage() else {
            throw ComicArchiveError.unreadable
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw ComicArchiveError.unreadable
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ComicArchiveError.unreadable
        }
        return output as Data
    }

    private func rgbaPixels(from cgImage: CGImage) throws -> [UInt8] {
        let width = cgImage.width
        let height = cgImage.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let context = try #require(
            pixels.withUnsafeMutableBytes { rawBuffer in
                CGContext(
                    data: rawBuffer.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                )
            }
        )
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }

    private func makeCBZ(
        at archiveURL: URL,
        files: [(path: String, data: Data)],
        directories: [String] = []
    ) throws {
        let fm = FileManager.default
        let stagingDir = archiveURL.deletingLastPathComponent()
            .appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        for directory in directories {
            let dirURL = stagingDir.appendingPathComponent(directory, isDirectory: true)
            try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
        }

        for file in files {
            let fileURL = stagingDir.appendingPathComponent(file.path, isDirectory: false)
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try file.data.write(to: fileURL)
        }

        let archive = try Archive(url: archiveURL, accessMode: .create)
        for directory in directories {
            try archive.addEntry(with: directory, relativeTo: stagingDir)
        }
        for file in files {
            try archive.addEntry(with: file.path, relativeTo: stagingDir)
        }
    }

    private func makeMinimalEncryptedZIP(localEncrypted: Bool, centralDirEncrypted: Bool) -> Data {
        func appendUInt16LE(_ buffer: inout Data, _ value: UInt16) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { buffer.append(contentsOf: $0) }
        }

        func appendUInt32LE(_ buffer: inout Data, _ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { buffer.append(contentsOf: $0) }
        }

        let fileName = Array("page1.png".utf8)
        let payload: [UInt8] = [0x01, 0x02, 0x03, 0x04]
        let localFlags: UInt16 = localEncrypted ? 0x0001 : 0x0000
        let centralFlags: UInt16 = centralDirEncrypted ? 0x0001 : 0x0000

        var data = Data()

        // Local File Header (30 bytes + filename + payload)
        data.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])
        appendUInt16LE(&data, 20)
        appendUInt16LE(&data, localFlags)
        appendUInt16LE(&data, 0) // Stored
        appendUInt16LE(&data, 0) // Mod time
        appendUInt16LE(&data, 0) // Mod date
        appendUInt32LE(&data, 0) // CRC-32
        appendUInt32LE(&data, UInt32(payload.count))
        appendUInt32LE(&data, UInt32(payload.count))
        appendUInt16LE(&data, UInt16(fileName.count))
        appendUInt16LE(&data, 0) // Extra length
        data.append(contentsOf: fileName)
        data.append(contentsOf: payload)

        let centralDirectoryOffset = UInt32(data.count)

        // Central Directory File Header (46 bytes + filename)
        data.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])
        appendUInt16LE(&data, 20) // Version made by
        appendUInt16LE(&data, 20) // Version needed
        appendUInt16LE(&data, centralFlags)
        appendUInt16LE(&data, 0) // Stored
        appendUInt16LE(&data, 0) // Mod time
        appendUInt16LE(&data, 0) // Mod date
        appendUInt32LE(&data, 0) // CRC-32
        appendUInt32LE(&data, UInt32(payload.count))
        appendUInt32LE(&data, UInt32(payload.count))
        appendUInt16LE(&data, UInt16(fileName.count))
        appendUInt16LE(&data, 0) // Extra length
        appendUInt16LE(&data, 0) // Comment length
        appendUInt16LE(&data, 0) // Disk number start
        appendUInt16LE(&data, 0) // Internal file attributes
        appendUInt32LE(&data, 0) // External file attributes
        appendUInt32LE(&data, 0) // Relative offset of local header
        data.append(contentsOf: fileName)

        let centralDirectorySize = UInt32(data.count) - centralDirectoryOffset

        // End of Central Directory Record (22 bytes)
        data.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])
        appendUInt16LE(&data, 0) // Number of this disk
        appendUInt16LE(&data, 0) // Disk where central directory starts
        appendUInt16LE(&data, 1) // Entries on this disk
        appendUInt16LE(&data, 1) // Total entries
        appendUInt32LE(&data, centralDirectorySize)
        appendUInt32LE(&data, centralDirectoryOffset)
        appendUInt16LE(&data, 0) // Comment length

        return data
    }

    @Test func filterAndSortExcludesJunkAndUsesNaturalOrder() {
        let input = [
            "__MACOSX/vol1/page1.png",
            "__MACOSX/._page1.png",
            "vol1/._page2.png",
            "._cover.jpg",
            ".DS_Store",
            "vol1/.DS_Store",
            "Thumbs.db",
            "vol1/thumbs.db",
            "ComicInfo.xml",
            "vol1/comicinfo.xml",
            "vol1/",
            "vol2\\",
            "",
            "readme.txt",
            "notes.md",
            "book.pdf",
            "vol1/noext",
            "vol10/page1.png",
            "vol2/page10.JPG",
            "vol1/page10.png",
            "vol1/page2.png",
            "vol2/page2.png",
            "vol1/page1.jpg",
            "vol2/page1.webp"
        ]

        let sorted = ComicArchiveDocument.filterAndSort(paths: input)

        #expect(sorted == [
            "vol1/page1.jpg",
            "vol1/page2.png",
            "vol1/page10.png",
            "vol2/page1.webp",
            "vol2/page2.png",
            "vol2/page10.JPG",
            "vol10/page1.png"
        ])
    }

    @Test func openDynamicCBZReadsPagesBoundsDrawAndThumbnail() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cbzURL = dir.appendingPathComponent("dynamic-sample.cbz")
        let p1Data = try makePNGData(width: 120, height: 180, red: 0.9, green: 0.1, blue: 0.1)
        let p2Data = try makePNGData(width: 100, height: 150, red: 0.1, green: 0.85, blue: 0.2)
        let p10Data = try makePNGData(width: 80, height: 120, red: 0.1, green: 0.2, blue: 0.9)

        try makeCBZ(
            at: cbzURL,
            files: [
                ("vol/page10.png", p10Data),
                ("__MACOSX/vol/._page1.png", Data("appledouble".utf8)),
                ("vol/._page2.png", Data("appledouble".utf8)),
                (".DS_Store", Data([0x00, 0x01, 0x02])),
                ("Thumbs.db", Data([0x03, 0x04])),
                ("ComicInfo.xml", Data("<ComicInfo />".utf8)),
                ("readme.txt", Data("not an image".utf8)),
                ("vol/page2.png", p2Data),
                ("vol/page1.png", p1Data)
            ],
            directories: ["empty_dir"]
        )

        let document = try ComicArchiveDocument(comicArchiveURL: cbzURL)
        #expect(document.pageCount == 3)

        let firstPage = try #require(document.page(at: 0) as? ComicImagePage)
        let secondPage = try #require(document.page(at: 1) as? ComicImagePage)
        let thirdPage = try #require(document.page(at: 2) as? ComicImagePage)

        #expect(firstPage.entryPath == "vol/page1.png")
        #expect(secondPage.entryPath == "vol/page2.png")
        #expect(thirdPage.entryPath == "vol/page10.png")

        #expect(firstPage.bounds(for: .mediaBox) == CGRect(x: 0, y: 0, width: 120, height: 180))
        #expect(secondPage.bounds(for: .mediaBox) == CGRect(x: 0, y: 0, width: 100, height: 150))
        #expect(thirdPage.bounds(for: .mediaBox) == CGRect(x: 0, y: 0, width: 80, height: 120))

        // Verify draw(with:to:) produces actual rendered pixels from the red first page.
        let width = 120
        let height = 180
        var pixelBuffer = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let drawContext = try #require(
            pixelBuffer.withUnsafeMutableBytes { rawBuffer in
                CGContext(
                    data: rawBuffer.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                )
            }
        )
        firstPage.draw(with: .mediaBox, to: drawContext)
        let renderedImage = try #require(drawContext.makeImage())
        #expect(renderedImage.width == width)
        #expect(renderedImage.height == height)

        let centerOffset = ((height / 2) * width + (width / 2)) * 4
        #expect(pixelBuffer[centerOffset + 3] > 0)
        #expect(pixelBuffer[centerOffset] > pixelBuffer[centerOffset + 2])

        // Verify thumbnail(of:for:) produces a non-empty image.
        let pageThumb = firstPage.thumbnail(of: CGSize(width: 60, height: 90), for: .mediaBox)
        #if os(iOS)
        let thumbCGImage = try #require(pageThumb.cgImage)
        #elseif os(macOS)
        var proposedRect = CGRect(origin: .zero, size: CGSize(width: 60, height: 90))
        let thumbCGImage = try #require(pageThumb.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil))
        #endif
        #expect(thumbCGImage.width > 0)
        #expect(thumbCGImage.height > 0)

        let archiveThumb = ComicArchiveDocument.thumbnail(
            at: cbzURL,
            pageIndex: 0,
            size: CGSize(width: 60, height: 90)
        )
        #expect(archiveThumb != nil)
    }

    @Test func encryptedZIPThrowsEncryptedError() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let localEncryptedURL = dir.appendingPathComponent("local-encrypted.cbz")
        try makeMinimalEncryptedZIP(localEncrypted: true, centralDirEncrypted: true)
            .write(to: localEncryptedURL)
        #expect(throws: ComicArchiveError.encrypted) {
            _ = try ComicArchiveDocument(comicArchiveURL: localEncryptedURL)
        }

        let centralOnlyEncryptedURL = dir.appendingPathComponent("central-encrypted.cbz")
        try makeMinimalEncryptedZIP(localEncrypted: false, centralDirEncrypted: true)
            .write(to: centralOnlyEncryptedURL)
        #expect(throws: ComicArchiveError.encrypted) {
            _ = try ComicArchiveDocument(comicArchiveURL: centralOnlyEncryptedURL)
        }
    }

    @Test func zipWithoutImagesThrowsNoImagesError() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cbzURL = dir.appendingPathComponent("no-images.cbz")
        try makeCBZ(
            at: cbzURL,
            files: [
                ("ComicInfo.xml", Data("<ComicInfo />".utf8)),
                ("readme.txt", Data("hello".utf8)),
                (".DS_Store", Data([0x01, 0x02])),
                ("__MACOSX/._p1.png", Data([0x05, 0x06]))
            ]
        )

        #expect(throws: ComicArchiveError.noImages) {
            _ = try ComicArchiveDocument(comicArchiveURL: cbzURL)
        }
    }

    // MARK: - Raw ZIP / DEFLATE Test Helpers

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                let mask = UInt32(bitPattern: -Int32(crc & 1))
                crc = (crc >> 1) ^ (0xEDB8_8320 & mask)
            }
        }
        return ~crc
    }

    private func appendUInt16LE(_ buffer: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { buffer.append(contentsOf: $0) }
    }

    private func appendUInt32LE(_ buffer: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { buffer.append(contentsOf: $0) }
    }

    private func appendUInt64LE(_ buffer: inout Data, _ value: UInt64) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { buffer.append(contentsOf: $0) }
    }

    private func makeRawDEFLATEStoredBlock(_ payload: Data) -> Data {
        precondition(payload.count <= Int(UInt16.max))
        let len = UInt16(payload.count)
        let nlen = ~len
        var deflated = Data([0x01]) // BFINAL=1, BTYPE=00 (uncompressed stored block)
        appendUInt16LE(&deflated, len)
        appendUInt16LE(&deflated, nlen)
        deflated.append(payload)
        return deflated
    }

    private func makeRawSingleEntryZIP(
        rawFileName: [UInt8],
        storedPayload: Data,
        compressionMethod: UInt16 = 0,
        flags: UInt16 = 0x0800,
        declaredUncompressedSize: UInt32? = nil,
        crc32Value: UInt32? = nil
    ) -> Data {
        let compressedSize = UInt32(storedPayload.count)
        let uncompressedSize = declaredUncompressedSize ?? UInt32(storedPayload.count)
        let checksum = crc32Value ?? crc32(storedPayload)

        var data = Data()

        // Local File Header (30 bytes + filename + payload)
        data.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])
        appendUInt16LE(&data, 20)
        appendUInt16LE(&data, flags)
        appendUInt16LE(&data, compressionMethod)
        appendUInt16LE(&data, 0)
        appendUInt16LE(&data, 0)
        appendUInt32LE(&data, checksum)
        appendUInt32LE(&data, compressedSize)
        appendUInt32LE(&data, uncompressedSize)
        appendUInt16LE(&data, UInt16(rawFileName.count))
        appendUInt16LE(&data, 0)
        data.append(contentsOf: rawFileName)
        data.append(storedPayload)

        let centralDirOffset = UInt32(data.count)

        // Central Directory File Header (46 bytes + filename)
        data.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])
        appendUInt16LE(&data, 20)
        appendUInt16LE(&data, 20)
        appendUInt16LE(&data, flags)
        appendUInt16LE(&data, compressionMethod)
        appendUInt16LE(&data, 0)
        appendUInt16LE(&data, 0)
        appendUInt32LE(&data, checksum)
        appendUInt32LE(&data, compressedSize)
        appendUInt32LE(&data, uncompressedSize)
        appendUInt16LE(&data, UInt16(rawFileName.count))
        appendUInt16LE(&data, 0)
        appendUInt16LE(&data, 0)
        appendUInt16LE(&data, 0)
        appendUInt16LE(&data, 0)
        appendUInt32LE(&data, 0)
        appendUInt32LE(&data, 0)
        data.append(contentsOf: rawFileName)

        let centralDirSize = UInt32(data.count) - centralDirOffset

        // End of Central Directory Record (22 bytes)
        data.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])
        appendUInt16LE(&data, 0)
        appendUInt16LE(&data, 0)
        appendUInt16LE(&data, 1)
        appendUInt16LE(&data, 1)
        appendUInt32LE(&data, centralDirSize)
        appendUInt32LE(&data, centralDirOffset)
        appendUInt16LE(&data, 0)

        return data
    }

    private func makeZIP64LocatorOverflowZIP(
        zip64EOCDOffset: UInt64,
        useSentinelEOCD: Bool,
        zip64RecordRemainingSize: UInt64? = nil
    ) -> Data {
        var data = Data()

        if let remainingSize = zip64RecordRemainingSize {
            // 56-byte ZIP64 End of Central Directory Record at offset 0
            data.append(contentsOf: [0x50, 0x4B, 0x06, 0x06])
            appendUInt64LE(&data, remainingSize)
            appendUInt16LE(&data, 45)
            appendUInt16LE(&data, 45)
            appendUInt32LE(&data, 0) // disk number
            appendUInt32LE(&data, 0) // CD start disk
            appendUInt64LE(&data, 0) // entries on disk
            appendUInt64LE(&data, 0) // total entries
            appendUInt64LE(&data, 0) // CD size
            appendUInt64LE(&data, 0) // CD offset
        } else {
            data.append(contentsOf: [UInt8](repeating: 0, count: 32))
        }

        // 20-byte ZIP64 End of Central Directory Locator
        data.append(contentsOf: [0x50, 0x4B, 0x06, 0x07])
        appendUInt32LE(&data, 0) // disk with ZIP64 EOCD
        appendUInt64LE(&data, zip64EOCDOffset)
        appendUInt32LE(&data, 1) // total disks

        // 22-byte EOCD
        data.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])
        appendUInt16LE(&data, useSentinelEOCD ? 0xFFFF : 0)
        appendUInt16LE(&data, useSentinelEOCD ? 0xFFFF : 0)
        appendUInt16LE(&data, useSentinelEOCD ? 0xFFFF : 0)
        appendUInt16LE(&data, useSentinelEOCD ? 0xFFFF : 0)
        appendUInt32LE(&data, useSentinelEOCD ? 0xFFFF_FFFF : 0)
        appendUInt32LE(&data, useSentinelEOCD ? 0xFFFF_FFFF : 0)
        appendUInt16LE(&data, 0)

        return data
    }

    // MARK: - #2 Extraction Bounds, reserveCapacity Cap & Probing Tests

    @Test func reserveCapacityCapClampsLargeAndOverflowValues() {
        #expect(ComicArchiveLimits.safeReserveCapacity(uncompressedSize: 0) == 0)
        #expect(ComicArchiveLimits.safeReserveCapacity(uncompressedSize: 1024, maxReserveBytes: 0) == 0)
        #expect(ComicArchiveLimits.safeReserveCapacity(uncompressedSize: 1024, maxReserveBytes: -1) == 0)
        #expect(ComicArchiveLimits.safeReserveCapacity(uncompressedSize: 4096) == 4096)
        #expect(
            ComicArchiveLimits.safeReserveCapacity(
                uncompressedSize: UInt64(ComicArchiveLimits.maxReserveCapacityBytes) + 123_456
            ) == ComicArchiveLimits.maxReserveCapacityBytes
        )
        #expect(
            ComicArchiveLimits.safeReserveCapacity(uncompressedSize: UInt64.max)
                == ComicArchiveLimits.maxReserveCapacityBytes
        )
    }

    @Test func extractEntryDataEnforcesDeclaredAndStreamedByteLimits() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Declared uncompressed size enforcement
        let normalPayload = Data(repeating: 0x5A, count: 2048)
        let normalURL = dir.appendingPathComponent("normal.cbz")
        try makeCBZ(at: normalURL, files: [("page1.png", normalPayload)])
        let normalArchive = try Archive(url: normalURL, accessMode: .read)
        let normalEntry = try #require(normalArchive["page1.png"])

        let extracted = try ComicArchiveDocument.extractEntryData(
            entry: normalEntry,
            in: normalArchive,
            maxEntryBytes: 4096
        )
        #expect(extracted == normalPayload)

        #expect(throws: ComicArchiveError.sizeLimitExceeded) {
            _ = try ComicArchiveDocument.extractEntryData(
                entry: normalEntry,
                in: normalArchive,
                maxEntryBytes: 1024
            )
        }

        // 2. Spoofed header (claims 10 bytes, actually inflates to 4096 bytes)
        let inflatedPayload = Data(repeating: 0x41, count: 4096)
        let deflatedStream = makeRawDEFLATEStoredBlock(inflatedPayload)
        let spoofedZIP = makeRawSingleEntryZIP(
            rawFileName: Array("spoofed.png".utf8),
            storedPayload: deflatedStream,
            compressionMethod: 8,
            declaredUncompressedSize: 10,
            crc32Value: crc32(inflatedPayload)
        )
        let spoofedURL = dir.appendingPathComponent("spoofed.cbz")
        try spoofedZIP.write(to: spoofedURL)

        let spoofedArchive = try Archive(url: spoofedURL, accessMode: .read)
        let spoofedEntry = try #require(spoofedArchive["spoofed.png"])
        #expect(spoofedEntry.uncompressedSize == 10)

        #expect(throws: ComicArchiveError.sizeLimitExceeded) {
            _ = try ComicArchiveDocument.extractEntryData(
                entry: spoofedEntry,
                in: spoofedArchive,
                maxEntryBytes: 512
            )
        }
    }

    @Test func cumulativeArchiveByteLimitThrowsSizeLimitExceeded() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let p1 = try makePNGData(width: 64, height: 64, red: 0.9, green: 0.2, blue: 0.2)
        let p2 = try makePNGData(width: 64, height: 64, red: 0.2, green: 0.8, blue: 0.3)
        let cbzURL = dir.appendingPathComponent("cumulative-cap.cbz")
        try makeCBZ(at: cbzURL, files: [("01.png", p1), ("02.png", p2)])

        #expect(throws: ComicArchiveError.sizeLimitExceeded) {
            _ = try ComicArchiveDocument(comicArchiveURL: cbzURL, maxTotalBytes: 100)
        }
    }

    @Test func probeImageSizeAbortsEarlyOnOversizedAndNonImageData() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let validPNG = try makePNGData(width: 64, height: 48, red: 0.2, green: 0.5, blue: 0.9)
        var paddedPNG = validPNG
        paddedPNG.append(Data(repeating: 0x00, count: 256 * 1024))

        let nonImageBytes = Data(repeating: 0x00, count: 256 * 1024)
        var fakePNGBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        fakePNGBytes.append(Data(repeating: 0x00, count: 256 * 1024))

        let cbzURL = dir.appendingPathComponent("probe-bounds.cbz")
        try makeCBZ(
            at: cbzURL,
            files: [
                ("padded.png", paddedPNG),
                ("nonimage.jpg", nonImageBytes),
                ("fake-png.png", fakePNGBytes)
            ]
        )

        let archive = try Archive(url: cbzURL, accessMode: .read)
        let paddedEntry = try #require(archive["padded.png"])
        let nonImageEntry = try #require(archive["nonimage.jpg"])
        let fakePNGEntry = try #require(archive["fake-png.png"])

        // 1. Valid PNG header aborts before reading trailing 256 KiB padding
        var paddedBytesRead = 0
        let probedSize = ComicArchiveDocument.probeImageSize(
            entry: paddedEntry,
            in: archive,
            maxProbeBytes: 256 * 1024,
            onChunkRead: { paddedBytesRead += $0 }
        )
        #expect(probedSize == CGSize(width: 64, height: 48))
        #expect(paddedBytesRead > 0 && paddedBytesRead < paddedPNG.count)

        // 2. Non-image zeros abort early without reading full 256 KiB
        var nonImageBytesRead = 0
        let nonImageResult = ComicArchiveDocument.probeImageSize(
            entry: nonImageEntry,
            in: archive,
            maxProbeBytes: 64 * 1024,
            onChunkRead: { nonImageBytesRead += $0 }
        )
        #expect(nonImageResult == nil)
        #expect(nonImageBytesRead < nonImageBytes.count)

        // 3. Fake PNG signature with no IHDR aborts at maxProbeBytes cap
        var fakePNGBytesRead = 0
        let fakePNGResult = ComicArchiveDocument.probeImageSize(
            entry: fakePNGEntry,
            in: archive,
            maxProbeBytes: 32 * 1024,
            onChunkRead: { fakePNGBytesRead += $0 }
        )
        #expect(fakePNGResult == nil)
        #expect(fakePNGBytesRead <= 48 * 1024)

        // 4. Oversized entry rejected immediately before streaming any bytes
        var oversizedBytesRead = 0
        let oversizedResult = ComicArchiveDocument.probeImageSize(
            entry: paddedEntry,
            in: archive,
            maxEntryBytes: 10,
            onChunkRead: { oversizedBytesRead += $0 }
        )
        #expect(oversizedResult == nil)
        #expect(oversizedBytesRead == 0)
    }

    // MARK: - #3 ZIP64 Locator UInt64 Addition Overflow Tests

    @Test func zip64LocatorOffsetOverflowDoesNotTrapAndRejectsCleanly() throws {
        #expect(ComicArchiveDocument.checkedEndOffset(offset: UInt64.max - 10, length: 56, fileSize: 1024) == nil)
        #expect(ComicArchiveDocument.checkedEndOffset(offset: UInt64.max, length: 1, fileSize: UInt64.max) == nil)
        #expect(ComicArchiveDocument.checkedEndOffset(offset: 100, length: 56, fileSize: 156) == 156)
        #expect(ComicArchiveDocument.checkedEndOffset(offset: 100, length: 57, fileSize: 156) == nil)

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let overflowSentinelURL = dir.appendingPathComponent("zip64-overflow-sentinel.cbz")
        try makeZIP64LocatorOverflowZIP(zip64EOCDOffset: UInt64.max - 10, useSentinelEOCD: true)
            .write(to: overflowSentinelURL)
        #expect(throws: ComicArchiveError.unreadable) {
            try ComicArchiveDocument.inspectZIPHeaders(at: overflowSentinelURL)
        }

        let overflowSmallEOCDURL = dir.appendingPathComponent("zip64-overflow-small.cbz")
        try makeZIP64LocatorOverflowZIP(zip64EOCDOffset: UInt64.max - 10, useSentinelEOCD: false)
            .write(to: overflowSmallEOCDURL)
        #expect(throws: ComicArchiveError.unreadable) {
            try ComicArchiveDocument.inspectZIPHeaders(at: overflowSmallEOCDURL)
        }

        let recordOverflowURL = dir.appendingPathComponent("zip64-record-overflow.cbz")
        try makeZIP64LocatorOverflowZIP(
            zip64EOCDOffset: 0,
            useSentinelEOCD: true,
            zip64RecordRemainingSize: UInt64.max - 4
        ).write(to: recordOverflowURL)
        #expect(throws: ComicArchiveError.unreadable) {
            try ComicArchiveDocument.inspectZIPHeaders(at: recordOverflowURL)
        }
    }

    // MARK: - #7 Non-UTF-8 CBZ Filename Decoding Tests

    @Test func decodeNonUTF8FilenamesAndPreserveTrailBackslash() {
        // UTF-8 (flagged and unflagged)
        let utf8Bytes = Data("漫畫/第1話/01.jpg".utf8)
        #expect(ComicArchiveDocument.decodeAndNormalizeEntryPath(utf8Bytes, isUTF8FlagSet: true) == "漫畫/第1話/01.jpg")
        #expect(ComicArchiveDocument.decodeAndNormalizeEntryPath(utf8Bytes, isUTF8FlagSet: false) == "漫畫/第1話/01.jpg")

        // Shift-JIS with 0x5C trail byte: "表" = 0x95 0x5C, "能" = 0x94 0x5C, "ソ" = 0x83 0x5C
        let sjisFolderBytes = Data([0x95, 0x5C, 0x2F, 0x30, 0x31, 0x2E, 0x6A, 0x70, 0x67]) // 表/01.jpg
        #expect(ComicArchiveDocument.decodeAndNormalizeEntryPath(sjisFolderBytes, isUTF8FlagSet: false) == "表/01.jpg")

        let sjisSingleFileBytes = Data([0x95, 0x5C, 0x2E, 0x6A, 0x70, 0x67]) // 表.jpg
        let decodedSingle = ComicArchiveDocument.decodeAndNormalizeEntryPath(sjisSingleFileBytes, isUTF8FlagSet: false)
        #expect(decodedSingle == "表.jpg")
        #expect(!decodedSingle.contains("/"))
        #expect(ComicArchiveDocument.shouldInclude(path: decodedSingle))

        // Shift-JIS with Windows '\' separators AND 0x5C trail bytes: "表\能\ソ.png"
        let sjisBackslashPathBytes = Data([
            0x95, 0x5C,             // 表
            0x5C,                   // '\'
            0x94, 0x5C,             // 能
            0x5C,                   // '\'
            0x83, 0x5C,             // ソ
            0x2E, 0x70, 0x6E, 0x67  // .png
        ])
        let rawDecodedSJIS = ComicArchiveDocument.decodeEntryFileName(sjisBackslashPathBytes, isUTF8FlagSet: false)
        #expect(rawDecodedSJIS == "表\\能\\ソ.png")
        let normalizedSJIS = ComicArchiveDocument.normalizeEntryPath(rawDecodedSJIS)
        #expect(normalizedSJIS == "表/能/ソ.png")
        #expect(ComicArchiveDocument.shouldInclude(path: normalizedSJIS))

        // Big5 (including "許功蓋" 0x5C trail bytes)
        let big5Basic = Data([0xA4, 0xA4, 0xA4, 0xE5, 0x2F, 0x30, 0x31, 0x2E, 0x6A, 0x70, 0x67]) // 中文/01.jpg
        #expect(ComicArchiveDocument.decodeAndNormalizeEntryPath(big5Basic, isUTF8FlagSet: false) == "中文/01.jpg")

        let big5Comic = Data([0xBA, 0xA9, 0xB5, 0x65, 0x2F, 0x30, 0x31, 0x2E, 0x6A, 0x70, 0x67]) // 漫畫/01.jpg
        #expect(ComicArchiveDocument.decodeAndNormalizeEntryPath(big5Comic, isUTF8FlagSet: false) == "漫畫/01.jpg")

        let big5BackslashTrail = Data([
            0xB3, 0x5C, 0xA5, 0x5C, 0xBB, 0x5C, // 許功蓋
            0x2F, 0x30, 0x31, 0x2E, 0x6A, 0x70, 0x67
        ])
        #expect(ComicArchiveDocument.decodeAndNormalizeEntryPath(big5BackslashTrail, isUTF8FlagSet: false) == "許功蓋/01.jpg")

        // GB18030 (2-byte and 4-byte)
        let gb18030TwoByte = Data([0xFE, 0x9F, 0x2F, 0x30, 0x31, 0x2E, 0x6A, 0x70, 0x67]) // 䶮/01.jpg
        #expect(ComicArchiveDocument.decodeAndNormalizeEntryPath(gb18030TwoByte, isUTF8FlagSet: false) == "䶮/01.jpg")

        let gb18030FourByte = Data([0x95, 0x32, 0x82, 0x36, 0x2F, 0x30, 0x31, 0x2E, 0x6A, 0x70, 0x67]) // 𠀀/01.jpg
        #expect(ComicArchiveDocument.decodeAndNormalizeEntryPath(gb18030FourByte, isUTF8FlagSet: false) == "𠀀/01.jpg")

        // CP437
        let cp437Bytes = Data([0x63, 0x61, 0x66, 0x82, 0x2F, 0x30, 0x31, 0x2E, 0x6A, 0x70, 0x67]) // café/01.jpg
        #expect(ComicArchiveDocument.decodeAndNormalizeEntryPath(cp437Bytes, isUTF8FlagSet: false) == "café/01.jpg")
    }

    @Test func openCBZWithShiftJISFilenamePreservesTrailBackslashAndLoadsPage() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pngData = try makePNGData(width: 32, height: 48, red: 0.2, green: 0.4, blue: 0.8)
        // Shift-JIS "表\ソ.png" with bit 11 unset (0x0000)
        let sjisRawName: [UInt8] = [0x95, 0x5C, 0x5C, 0x83, 0x5C, 0x2E, 0x70, 0x6E, 0x67]
        let zipData = makeRawSingleEntryZIP(
            rawFileName: sjisRawName,
            storedPayload: pngData,
            compressionMethod: 0,
            flags: 0x0000
        )

        let cbzURL = dir.appendingPathComponent("sjis-trail-backslash.cbz")
        try zipData.write(to: cbzURL)

        let document = try ComicArchiveDocument(comicArchiveURL: cbzURL)
        #expect(document.pageCount == 1)

        let page = try #require(document.page(at: 0) as? ComicImagePage)
        #expect(page.entryPath == "表/ソ.png")
        #expect(page.bounds(for: .mediaBox) == CGRect(x: 0, y: 0, width: 32, height: 48))

        let thumb = page.thumbnail(of: CGSize(width: 32, height: 48), for: .mediaBox)
        #if os(iOS)
        let thumbCG = try #require(thumb.cgImage)
        #elseif os(macOS)
        var rect = CGRect(origin: .zero, size: CGSize(width: 32, height: 48))
        let thumbCG = try #require(thumb.cgImage(forProposedRect: &rect, context: nil, hints: nil))
        #endif
        #expect(thumbCG.width > 0)
        #expect(thumbCG.height > 0)
    }

    // MARK: - #8 CBZ UTI Support Tests

    @Test func supportedDocumentUTTypesIncludePDFAndCBZExtension() {
        let supportedDocs = UTType.supportedDocumentTypes
        let supportedCBZ = UTType.supportedCBZTypes

        #expect(supportedDocs.contains(.pdf))
        #expect(supportedDocs.contains(.cbz))
        #expect(supportedCBZ.contains(.cbz))

        if let cbzFromExt = UTType(filenameExtension: "cbz") {
            #expect(ComicFileFormat.isCBZ(contentType: cbzFromExt))
            #expect(supportedCBZ.contains(where: { cbzFromExt.conforms(to: $0) || $0 == cbzFromExt }))
        }
        #expect(
            supportedCBZ.contains(where: { type in
                type.preferredFilenameExtension?.lowercased() == "cbz"
                    || (type.tags[.filenameExtension]?.contains(where: { $0.lowercased() == "cbz" }) == true)
            })
        )

        #expect(ComicFileFormat.isCBZ(contentType: .cbz))
        #expect(!ComicFileFormat.isCBZ(contentType: .pdf))
        #expect(ComicFileFormat.isSupportedDocument(url: URL(fileURLWithPath: "/tmp/book.pdf")))
        #expect(ComicFileFormat.isSupportedDocument(url: URL(fileURLWithPath: "/tmp/comic.cbz")))
        #expect(!ComicFileFormat.isSupportedDocument(url: URL(fileURLWithPath: "/tmp/notes.txt")))
    }

    // MARK: - Batch 4 Regression Tests (#9, #10)

    @Test func transparentPNGCBZThumbnailFillsOpaqueWhiteBackground() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let transparentPNG = try makeTransparentPNGData(
            width: 64,
            height: 64,
            inset: 16,
            red: 0.85,
            green: 0.15,
            blue: 0.15
        )
        let cbzURL = dir.appendingPathComponent("transparent.cbz")
        try makeCBZ(at: cbzURL, files: [("01.png", transparentPNG)])

        let document = try ComicArchiveDocument(comicArchiveURL: cbzURL)
        let page = try #require(document.page(at: 0) as? ComicImagePage)

        let pageThumb = page.thumbnail(of: CGSize(width: 64, height: 64), for: .mediaBox)
        let archiveThumb = try #require(
            ComicArchiveDocument.thumbnail(at: cbzURL, pageIndex: 0, size: CGSize(width: 64, height: 64))
        )

        #if os(iOS)
        let pageCG = try #require(pageThumb.cgImage)
        let archiveCG = try #require(archiveThumb.cgImage)
        #elseif os(macOS)
        var pageRect = CGRect(origin: .zero, size: CGSize(width: 64, height: 64))
        let pageCG = try #require(pageThumb.cgImage(forProposedRect: &pageRect, context: nil, hints: nil))
        var archiveRect = CGRect(origin: .zero, size: CGSize(width: 64, height: 64))
        let archiveCG = try #require(archiveThumb.cgImage(forProposedRect: &archiveRect, context: nil, hints: nil))
        #endif

        for cgImage in [pageCG, archiveCG] {
            let pixels = try rgbaPixels(from: cgImage)
            // Top-left transparent corner should be composited onto opaque white.
            #expect(pixels[0] >= 250)
            #expect(pixels[1] >= 250)
            #expect(pixels[2] >= 250)
            #expect(pixels[3] == 255)

            // Center square should preserve red artwork.
            let centerOffset = ((cgImage.height / 2) * cgImage.width + (cgImage.width / 2)) * 4
            #expect(pixels[centerOffset + 3] == 255)
            #expect(pixels[centerOffset] > pixels[centerOffset + 1])
            #expect(pixels[centerOffset] > pixels[centerOffset + 2])
        }
    }

    @Test func targetPixelBucketCapsAt8192() {
        #expect(ComicImagePage.targetPixelBucket(requestedMaxEdge: 20_000, sourceMaxEdge: 20_000) == 8192)
        #expect(
            ComicImagePage.targetPixelBucket(
                requestedMaxEdge: .greatestFiniteMagnitude,
                sourceMaxEdge: .greatestFiniteMagnitude
            ) == 8192
        )
        #expect(ComicImagePage.targetPixelBucket(requestedMaxEdge: 20_000, sourceMaxEdge: 3000) == 3000)
        #expect(ComicImagePage.targetPixelBucket(requestedMaxEdge: 500, sourceMaxEdge: 20_000) == 512)
        #expect(ComicImagePage.targetPixelBucket(requestedMaxEdge: .nan, sourceMaxEdge: 20_000) == 4096)
    }

    @Test func cbzThumbnailCacheIsIsolatedFromReaderImageCache() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let png1 = try makePNGData(width: 64, height: 64, red: 0.9, green: 0.1, blue: 0.1)
        let png2 = try makePNGData(width: 64, height: 64, red: 0.1, green: 0.9, blue: 0.1)
        let png3 = try makePNGData(width: 64, height: 64, red: 0.1, green: 0.1, blue: 0.9)
        let png4 = try makePNGData(width: 64, height: 64, red: 0.9, green: 0.9, blue: 0.1)
        let png5 = try makePNGData(width: 64, height: 64, red: 0.9, green: 0.1, blue: 0.9)

        let cbzURL = dir.appendingPathComponent("cache-isolation.cbz")
        let files: [(path: String, data: Data)] = [
            ("01.png", png1),
            ("02.png", png2),
            ("03.png", png3),
            ("04.png", png4),
            ("05.png", png5)
        ]
        try makeCBZ(at: cbzURL, files: files)

        let archive = try Archive(url: cbzURL, accessMode: .read)
        var entriesByPath: [String: Entry] = [:]
        for item in files {
            entriesByPath[item.path] = try #require(archive[item.path])
        }

        let reader = ComicArchiveReader(
            archiveURL: cbzURL,
            archive: archive,
            entriesByPath: entriesByPath,
            readerCacheCountLimit: 2,
            thumbnailCacheCountLimit: 2
        )

        // Populate main reader imageCache with page 1.
        _ = try #require(reader.decodedImage(for: "01.png", maxPixelSize: 64, cacheKind: .reader))
        #expect(reader.cachedImage(for: "01.png", maxPixelSize: 64, cacheKind: .reader) != nil)

        // Render thumbnails for all 5 pages via ComicImagePage.thumbnail (uses .thumbnail cache).
        for item in files {
            let page = ComicImagePage(
                archiveURL: cbzURL,
                entryPath: item.path,
                pixelSize: CGSize(width: 64, height: 64),
                reader: reader
            )
            _ = page.thumbnail(of: CGSize(width: 32, height: 32), for: .mediaBox)
        }

        // Thumbnail rendering must not evict page 1 from reader cache or pollute reader cache with page 2.
        #expect(reader.cachedImage(for: "01.png", maxPixelSize: 64, cacheKind: .reader) != nil)
        #expect(reader.cachedImage(for: "02.png", maxPixelSize: 64, cacheKind: .reader) == nil)
        #expect(reader.cachedImage(for: "05.png", maxPixelSize: 64, cacheKind: .thumbnail) != nil)
    }
}
