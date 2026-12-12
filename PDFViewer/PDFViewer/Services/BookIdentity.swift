import CryptoKit
import Foundation

enum BookIdentity {
    private static let tailReadLimit: UInt64 = 65_536
    private static let contentChunkSize: UInt64 = 65_536
    private static let fullHashThreshold: UInt64 = contentChunkSize * 2
    private static let digestByteCount = 16

    private static let pdfMagic: [UInt8] = [0x25, 0x50, 0x44, 0x46] // "%PDF"
    private static let trailerToken: [UInt8] = [0x74, 0x72, 0x61, 0x69, 0x6C, 0x65, 0x72] // "trailer"
    private static let idKeyToken: [UInt8] = [0x2F, 0x49, 0x44] // "/ID"

    static func bookID(for url: URL) -> String? {
        guard let (handle, fileSize) = openRegularFile(at: url) else {
            return nil
        }
        defer { try? handle.close() }

        let isPDF: Bool
        if url.pathExtension.lowercased() == "pdf" {
            isPDF = true
        } else if let header = readBytes(from: handle, offset: 0, count: pdfMagic.count),
                  header == pdfMagic {
            isPDF = true
        } else {
            isPDF = false
        }

        if isPDF, let pdfIDBytes = extractPDFTrailerID(from: handle, fileSize: fileSize) {
            return "i" + hexPrefix16(of: SHA256.hash(data: pdfIDBytes))
        }

        return contentHashID(from: handle, fileSize: fileSize)
    }

    static func contentHashID(for url: URL) -> String? {
        guard let (handle, fileSize) = openRegularFile(at: url) else {
            return nil
        }
        defer { try? handle.close() }

        return contentHashID(from: handle, fileSize: fileSize)
    }

    // MARK: - File reading

    private static func openRegularFile(at url: URL) -> (FileHandle, UInt64)? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else {
            return nil
        }

        do {
            let handle = try FileHandle(forReadingFrom: url)
            do {
                let fileSize = try handle.seekToEnd()
                return (handle, fileSize)
            } catch {
                try? handle.close()
                return nil
            }
        } catch {
            return nil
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

    // MARK: - Content hash

    private static func contentHashID(from handle: FileHandle, fileSize: UInt64) -> String? {
        var hasher = SHA256()

        var bigEndianSize = fileSize.bigEndian
        withUnsafeBytes(of: &bigEndianSize) { sizeBytes in
            hasher.update(bufferPointer: sizeBytes)
        }

        do {
            if fileSize < fullHashThreshold {
                try handle.seek(toOffset: 0)
                while let chunk = try handle.read(upToCount: Int(contentChunkSize)), !chunk.isEmpty {
                    hasher.update(data: chunk)
                }
            } else {
                guard let head = readBytes(from: handle, offset: 0, count: Int(contentChunkSize)),
                      head.count == Int(contentChunkSize),
                      let tail = readBytes(
                          from: handle,
                          offset: fileSize - contentChunkSize,
                          count: Int(contentChunkSize)
                      ),
                      tail.count == Int(contentChunkSize)
                else {
                    return nil
                }
                hasher.update(data: head)
                hasher.update(data: tail)
            }
        } catch {
            return nil
        }

        return "h" + hexPrefix16(of: hasher.finalize())
    }

    private static func hexPrefix16(of digest: SHA256.Digest) -> String {
        var output = ""
        output.reserveCapacity(digestByteCount * 2)
        for byte in digest.prefix(digestByteCount) {
            output.append(hexChar(byte >> 4))
            output.append(hexChar(byte & 0x0F))
        }
        return output
    }

    private static func hexChar(_ nibble: UInt8) -> Character {
        let ascii: UInt8 = nibble < 10 ? (0x30 + nibble) : (0x61 + nibble - 10)
        return Character(UnicodeScalar(ascii))
    }

    // MARK: - PDF /ID parser

    private static func extractPDFTrailerID(from handle: FileHandle, fileSize: UInt64) -> [UInt8]? {
        guard fileSize > 0 else { return nil }
        let tailLength = min(fileSize, tailReadLimit)
        let startOffset = fileSize - tailLength
        guard let tail = readBytes(from: handle, offset: startOffset, count: Int(tailLength)),
              !tail.isEmpty
        else {
            return nil
        }

        let searchStart: Int
        if let trailerEnd = findLastTrailerTokenEnd(in: tail) {
            searchStart = trailerEnd
        } else {
            searchStart = 0
        }

        var lastValidID: [UInt8]?
        var index = searchStart

        while index + idKeyToken.count <= tail.count {
            if tail[index] == idKeyToken[0],
               tail[index + 1] == idKeyToken[1],
               tail[index + 2] == idKeyToken[2] {
                let afterKey = index + idKeyToken.count
                if afterKey < tail.count,
                   isPDFWhitespace(tail[afterKey]) || tail[afterKey] == 0x5B { // '['
                    if let parsed = parseIDArrayFirstHexString(in: tail, from: afterKey) {
                        lastValidID = parsed
                    }
                }
            }
            index += 1
        }

        return lastValidID
    }

    private static func findLastTrailerTokenEnd(in bytes: [UInt8]) -> Int? {
        let tokenCount = trailerToken.count
        guard bytes.count > tokenCount else { return nil }

        var index = bytes.count - tokenCount - 1
        while index >= 0 {
            if matches(trailerToken, in: bytes, at: index) {
                let validBefore = index == 0 || !isASCIIAlphanumeric(bytes[index - 1])
                let afterIndex = index + tokenCount
                let validAfter = afterIndex < bytes.count
                    && (isPDFWhitespace(bytes[afterIndex]) || bytes[afterIndex] == 0x3C) // '<'
                if validBefore && validAfter {
                    return afterIndex
                }
            }
            index -= 1
        }
        return nil
    }

    private static func parseIDArrayFirstHexString(in bytes: [UInt8], from startIndex: Int) -> [UInt8]? {
        var cursor = skipPDFWhitespace(in: bytes, from: startIndex)
        guard cursor < bytes.count, bytes[cursor] == 0x5B else { return nil } // '['
        cursor = skipPDFWhitespace(in: bytes, from: cursor + 1)
        guard cursor < bytes.count, bytes[cursor] == 0x3C else { return nil } // '<'
        cursor += 1

        var nibbles: [UInt8] = []
        var closed = false

        while cursor < bytes.count {
            let byte = bytes[cursor]
            if byte == 0x3E { // '>'
                closed = true
                break
            } else if isPDFWhitespace(byte) {
                cursor += 1
            } else if let nibble = hexNibble(byte) {
                nibbles.append(nibble)
                cursor += 1
            } else {
                return nil
            }
        }

        guard closed, !nibbles.isEmpty else { return nil }

        if nibbles.count % 2 != 0 {
            nibbles.append(0)
        }

        var idBytes: [UInt8] = []
        idBytes.reserveCapacity(nibbles.count / 2)
        var i = 0
        while i + 1 < nibbles.count {
            idBytes.append((nibbles[i] << 4) | nibbles[i + 1])
            i += 2
        }

        guard !idBytes.isEmpty, !idBytes.allSatisfy({ $0 == 0 }) else {
            return nil
        }
        return idBytes
    }

    private static func skipPDFWhitespace(in bytes: [UInt8], from startIndex: Int) -> Int {
        var cursor = startIndex
        while cursor < bytes.count, isPDFWhitespace(bytes[cursor]) {
            cursor += 1
        }
        return cursor
    }

    private static func matches(_ pattern: [UInt8], in bytes: [UInt8], at index: Int) -> Bool {
        guard index >= 0, index + pattern.count <= bytes.count else { return false }
        for offset in 0..<pattern.count {
            if bytes[index + offset] != pattern[offset] {
                return false
            }
        }
        return true
    }

    private static func isPDFWhitespace(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x00, 0x09, 0x0A, 0x0C, 0x0D, 0x20:
            return true
        default:
            return false
        }
    }

    private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39:
            return byte - 0x30
        case 0x41...0x46:
            return byte - 0x41 + 10
        case 0x61...0x66:
            return byte - 0x61 + 10
        default:
            return nil
        }
    }
}
