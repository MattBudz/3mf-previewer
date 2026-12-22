import Compression
import Foundation

enum ThreeMFError: LocalizedError {
    case notAZip, corrupt(String), tooLarge, noGeometry

    var errorDescription: String? {
        switch self {
        case .notAZip: return "This file is not a valid 3MF package."
        case .corrupt(let what): return "This 3MF file is damaged (\(what))."
        case .tooLarge: return "This 3MF file is too large to preview."
        case .noGeometry: return "This 3MF file contains no printable model."
        }
    }
}

/// Minimal read-only ZIP reader. Supports stored and deflated entries, and ZIP64.
/// Every offset is bounds-checked because 3MF files usually come from the internet.
final class ZipArchive {
    struct Entry {
        let method: Int
        let compressedSize: Int
        let size: Int
        let headerOffset: Int
    }

    static let maxEntrySize = 600_000_000

    private let data: Data
    private var entries: [String: Entry] = [:]
    private var lowercasedNames: [String: String] = [:]

    init(url: URL) throws {
        data = try Data(contentsOf: url, options: .mappedIfSafe)
        try readDirectory()
    }

    /// Finds an entry by name. Falls back to a case-insensitive match, as the OPC standard requires.
    func entry(_ name: String) -> Entry? {
        let key = name.hasPrefix("/") ? String(name.dropFirst()) : name
        if let exact = entries[key] { return exact }
        return lowercasedNames[key.lowercased()].flatMap { entries[$0] }
    }

    func read(_ name: String, maxSize: Int = maxEntrySize) throws -> Data? {
        guard let e = entry(name) else { return nil }
        guard e.size <= maxSize else { throw ThreeMFError.tooLarge }
        guard try u32(e.headerOffset) == 0x0403_4b50 else { throw ThreeMFError.corrupt("bad entry header") }
        let start = e.headerOffset + 30 + (try u16(e.headerOffset + 26)) + (try u16(e.headerOffset + 28))
        guard e.compressedSize <= data.count - start else { throw ThreeMFError.corrupt("truncated entry") }
        if e.size == 0 { return Data() }

        switch e.method {
        case 0:
            guard e.size == e.compressedSize else { throw ThreeMFError.corrupt("bad stored entry") }
            return data.subdata(in: start..<(start + e.size))
        case 8:
            guard let out = malloc(e.size) else { throw ThreeMFError.tooLarge }
            let written = data.withUnsafeBytes { raw -> Int in
                let src = raw.bindMemory(to: UInt8.self).baseAddress! + start
                // COMPRESSION_ZLIB is raw deflate, which is what ZIP uses.
                return compression_decode_buffer(out.assumingMemoryBound(to: UInt8.self), e.size,
                                                 src, e.compressedSize, nil, COMPRESSION_ZLIB)
            }
            guard written == e.size else {
                free(out)
                throw ThreeMFError.corrupt("cannot decompress entry")
            }
            return Data(bytesNoCopy: out, count: e.size, deallocator: .free)
        default:
            throw ThreeMFError.corrupt("unsupported compression")
        }
    }

    // MARK: - Directory

    private func readDirectory() throws {
        guard data.count >= 22 else { throw ThreeMFError.notAZip }
        var end = data.count - 22
        let lowest = max(0, data.count - 22 - 65_535)
        while try u32(end) != 0x0605_4b50 {
            end -= 1
            if end < lowest { throw ThreeMFError.notAZip }
        }

        var count = try u16(end + 10)
        var offset = try u32(end + 16)
        if count == 0xFFFF || offset == 0xFFFF_FFFF, end >= 20, try u32(end - 20) == 0x0706_4b50 {
            let end64 = try u64(end - 12)
            guard try u32(end64) == 0x0606_4b50 else { throw ThreeMFError.corrupt("bad ZIP64 directory") }
            count = try u64(end64 + 32)
            offset = try u64(end64 + 48)
        }

        for _ in 0..<count {
            guard try u32(offset) == 0x0201_4b50 else { throw ThreeMFError.corrupt("bad directory") }
            let nameLength = try u16(offset + 28)
            let extraLength = try u16(offset + 30)
            let commentLength = try u16(offset + 32)
            var compressed = try u32(offset + 20)
            var size = try u32(offset + 24)
            var header = try u32(offset + 42)
            let nameStart = offset + 46
            let extraEnd = nameStart + nameLength + extraLength
            guard extraEnd <= data.count else { throw ThreeMFError.corrupt("truncated directory") }

            if size == 0xFFFF_FFFF || compressed == 0xFFFF_FFFF || header == 0xFFFF_FFFF {
                var p = nameStart + nameLength
                while p + 4 <= extraEnd {
                    let length = try u16(p + 2)
                    if try u16(p) == 1 {
                        var q = p + 4
                        if size == 0xFFFF_FFFF { size = try u64(q); q += 8 }
                        if compressed == 0xFFFF_FFFF { compressed = try u64(q); q += 8 }
                        if header == 0xFFFF_FFFF { header = try u64(q) }
                        break
                    }
                    p += 4 + length
                }
            }

            let name = String(decoding: data[nameStart..<(nameStart + nameLength)], as: UTF8.self)
            lowercasedNames[name.lowercased()] = name
            entries[name] = Entry(method: try u16(offset + 10), compressedSize: compressed,
                                  size: size, headerOffset: header)
            offset = extraEnd + commentLength
        }
    }

    private func integer(_ offset: Int, _ width: Int) throws -> UInt64 {
        guard offset >= 0, offset <= data.count - width else { throw ThreeMFError.corrupt("truncated file") }
        var value: UInt64 = 0
        for i in 0..<width { value |= UInt64(data[offset + i]) << (8 * UInt64(i)) }
        return value
    }

    private func u16(_ o: Int) throws -> Int { Int(try integer(o, 2)) }
    private func u32(_ o: Int) throws -> Int { Int(try integer(o, 4)) }
    private func u64(_ o: Int) throws -> Int {
        // The limit keeps later offset arithmetic from overflowing.
        let value = try integer(o, 8)
        guard value < 1 << 48 else { throw ThreeMFError.corrupt("bad 64-bit value") }
        return Int(value)
    }
}
