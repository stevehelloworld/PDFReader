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
}
