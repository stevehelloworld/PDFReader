import CoreGraphics
import Foundation
import Testing
@testable import PDFViewer

struct BookIdentityTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookIdentityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeCGPDF(at url: URL, title: String, fillWidth: CGFloat) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 200, height: 300)
        let auxInfo: [CFString: Any] = [
            kCGPDFContextTitle: title
        ]
        guard let context = CGContext(url as CFURL, mediaBox: &mediaBox, auxInfo as CFDictionary) else {
            Issue.record("Failed to create CGContext for PDF at \(url.path)")
            return
        }
        context.beginPDFPage(nil)
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1.0)
        context.fill(CGRect(x: 10, y: 10, width: fillWidth, height: 100))
        context.endPDFPage()
        context.closePDF()
    }

    private func makeMinimalPDF(at url: URL, bodyText: String, trailerIDLine: String?) throws {
        let content = """
        %PDF-1.4
        1 0 obj
        << /Type /Catalog /Pages 2 0 R >>
        endobj
        2 0 obj
        << /Type /Pages /Kids [3 0 R] /Count 1 >>
        endobj
        3 0 obj
        << /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >>
        endobj
        % \(bodyText)
        xref
        0 4
        0000000000 65535 f 
        0000000009 00000 n 
        0000000058 00000 n 
        0000000115 00000 n 
        trailer
        << /Size 4 /Root 1 0 R\(trailerIDLine.map { " \($0)" } ?? "") >>
        startxref
        190
        %%EOF
        """
        try Data(content.utf8).write(to: url)
    }

    private func makeBinaryFile(at url: URL, size: Int, seed: UInt8) throws {
        var bytes = [UInt8](repeating: 0, count: size)
        for index in bytes.indices {
            bytes[index] = seed &+ UInt8(index & 0xFF)
        }
        try Data(bytes).write(to: url)
    }

    @Test func cgContextPDFCopyRenameAndMoveKeepSameID() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let subDir = dir.appendingPathComponent("nested-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let originalURL = dir.appendingPathComponent("secret-comic-title.pdf")
        try makeCGPDF(at: originalURL, title: "Book One", fillWidth: 80)

        let copyURL = dir.appendingPathComponent("copy-renamed.pdf")
        try FileManager.default.copyItem(at: originalURL, to: copyURL)

        let movedURL = subDir.appendingPathComponent("another-name.pdf")
        try FileManager.default.moveItem(at: copyURL, to: movedURL)

        let originalID = try #require(BookIdentity.bookID(for: originalURL))
        let movedID = try #require(BookIdentity.bookID(for: movedURL))

        #expect(originalID == movedID)
        #expect(originalID.count == 33)
        #expect(originalID.hasPrefix("i"))
        #expect(("p." + originalID).utf8.count < 64)
        #expect(!originalID.contains("secret"))
        #expect(!originalID.contains("nested"))
    }

    @Test func differentCGContextPDFsHaveDifferentIDs() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let firstURL = dir.appendingPathComponent("first.pdf")
        let secondURL = dir.appendingPathComponent("second.pdf")
        try makeCGPDF(at: firstURL, title: "First Book", fillWidth: 50)
        try makeCGPDF(at: secondURL, title: "Second Book", fillWidth: 120)

        let firstID = try #require(BookIdentity.bookID(for: firstURL))
        let secondID = try #require(BookIdentity.bookID(for: secondURL))

        #expect(firstID != secondID)
        #expect(firstID.count == 33)
        #expect(secondID.count == 33)
    }

    @Test func minimalPDFWithoutIDFallsBackToContentHash() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfA = dir.appendingPathComponent("alpha-name.pdf")
        let pdfACopy = dir.appendingPathComponent("renamed-copy.pdf")
        let pdfB = dir.appendingPathComponent("beta-name.pdf")

        try makeMinimalPDF(at: pdfA, bodyText: "Comic Volume 1", trailerIDLine: nil)
        try FileManager.default.copyItem(at: pdfA, to: pdfACopy)
        try makeMinimalPDF(at: pdfB, bodyText: "Comic Volume 2", trailerIDLine: nil)

        let idA = try #require(BookIdentity.bookID(for: pdfA))
        let idACopy = try #require(BookIdentity.bookID(for: pdfACopy))
        let idB = try #require(BookIdentity.bookID(for: pdfB))

        #expect(idA.hasPrefix("h"))
        #expect(idA == idACopy)
        #expect(idA != idB)
        #expect(idA.count == 33)
        #expect(("p." + idA).utf8.count < 64)
        #expect(!idA.contains("alpha"))
    }

    @Test func allZeroPDFFallsBackToContentHashWhileValidHexUsesIDPrefix() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let zeroIDURL = dir.appendingPathComponent("zero.pdf")
        let validIDURL = dir.appendingPathComponent("valid.pdf")

        try makeMinimalPDF(
            at: zeroIDURL,
            bodyText: "Zero ID",
            trailerIDLine: "/ID [<0000000000000000> <0000000000000000>]"
        )
        try makeMinimalPDF(
            at: validIDURL,
            bodyText: "Valid ID",
            trailerIDLine: "/ID [<0123456789ABCDEF0123456789ABCDEF> <FEDCBA9876543210FEDCBA9876543210>]"
        )

        let zeroResult = try #require(BookIdentity.bookID(for: zeroIDURL))
        let zeroHash = try #require(BookIdentity.contentHashID(for: zeroIDURL))
        let validResult = try #require(BookIdentity.bookID(for: validIDURL))

        #expect(zeroResult == zeroHash)
        #expect(zeroResult.hasPrefix("h"))
        #expect(validResult.hasPrefix("i"))
        #expect(validResult.count == 33)
    }

    @Test func nonPDFBinaryFilesUseContentHashID() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let subDir = dir.appendingPathComponent("archive-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let smallFile = dir.appendingPathComponent("volume-01.cbz")
        let smallCopy = subDir.appendingPathComponent("volume-01-copy.cbz")
        let largeFile = dir.appendingPathComponent("volume-02-large.cbz")
        let largeModifiedMiddle = dir.appendingPathComponent("volume-02-middle.cbz")

        try makeBinaryFile(at: smallFile, size: 32_768, seed: 1)
        try FileManager.default.copyItem(at: smallFile, to: smallCopy)
        try makeBinaryFile(at: largeFile, size: 196_608, seed: 2)
        try makeBinaryFile(at: largeModifiedMiddle, size: 196_608, seed: 3)

        let smallBookID = try #require(BookIdentity.bookID(for: smallFile))
        let smallContentID = try #require(BookIdentity.contentHashID(for: smallFile))
        let smallCopyID = try #require(BookIdentity.contentHashID(for: smallCopy))
        let largeID = try #require(BookIdentity.contentHashID(for: largeFile))
        let largeOtherID = try #require(BookIdentity.contentHashID(for: largeModifiedMiddle))

        #expect(smallBookID == smallContentID)
        #expect(smallContentID == smallCopyID)
        #expect(smallContentID.hasPrefix("h"))
        #expect(smallContentID.count == 33)
        #expect(("p." + smallContentID).utf8.count < 64)
        #expect(largeID.hasPrefix("h"))
        #expect(largeID.count == 33)
        #expect(largeID != smallContentID)
        #expect(largeID != largeOtherID)
        #expect(!smallContentID.contains("volume"))
        #expect(!smallContentID.contains("archive"))
    }

    @Test func missingFileOrDirectoryReturnsNil() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let missing = dir.appendingPathComponent("does-not-exist.pdf")
        #expect(BookIdentity.bookID(for: missing) == nil)
        #expect(BookIdentity.contentHashID(for: missing) == nil)
        #expect(BookIdentity.bookID(for: dir) == nil)
        #expect(BookIdentity.contentHashID(for: dir) == nil)
    }
}
