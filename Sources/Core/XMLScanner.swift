import Foundation

/// Small, fast XML tag scanner. It reports tags and attributes and ignores text.
/// Foundation's XMLParser needs many seconds for the 250 MB models that slicers produce.
struct XMLScanner {
    typealias Bytes = UnsafeBufferPointer<UInt8>

    private let base: UnsafePointer<UInt8>
    private var p: Int = 0
    private let end: Int

    /// Name of the current tag, without its namespace prefix.
    private(set) var name: Bytes
    private(set) var isClosing = false
    private(set) var isSelfClosing = false
    private var inTag = false

    init(_ bytes: Bytes) {
        base = bytes.baseAddress!
        end = bytes.count
        name = Bytes(start: base, count: 0)
    }

    /// Moves to the next tag. Returns false at the end of the document.
    mutating func nextTag() -> Bool {
        while inTag, nextAttribute() != nil {}
        while true {
            guard p < end, let hit = memchr(base + p, 0x3C, end - p) else { return false }
            p = base.distance(to: hit.assumingMemoryBound(to: UInt8.self)) + 1
            guard p < end else { return false }
            if base[p] == 0x3F { continue } // <?xml ... ?>
            if base[p] == 0x21 { // comment, CDATA or DOCTYPE
                if starts("!--") { skip(past: "-->") } else if starts("![CDATA[") { skip(past: "]]>") }
                continue
            }
            isClosing = base[p] == 0x2F
            if isClosing { p += 1 }
            isSelfClosing = false
            name = readName()
            inTag = true
            return true
        }
    }

    /// Returns the next attribute of the current tag, or nil when the tag ends.
    @inline(__always)
    mutating func nextAttribute() -> (name: Bytes, value: Bytes)? {
        guard inTag else { return nil }
        while p < end {
            let c = base[p]
            if c == 0x3E { p += 1; inTag = false; return nil }
            if c == 0x2F { isSelfClosing = true; p += 1; continue }
            if c <= 0x20 { p += 1; continue }
            let attribute = readName()
            while p < end, base[p] != 0x22, base[p] != 0x27, base[p] != 0x3E { p += 1 }
            guard p < end, base[p] != 0x3E else { continue }
            let quote = base[p]
            p += 1
            let start = p
            while p < end, base[p] != quote { p += 1 }
            let value = Bytes(start: base + start, count: p - start)
            p = min(p + 1, end)
            return (attribute, value)
        }
        inTag = false
        return nil
    }

    /// All remaining attributes of the current tag. Use only for tags that occur a few times.
    /// Very long values and more than 64 attributes are ignored. Real files have neither.
    mutating func attributes() -> [String: String] {
        var result: [String: String] = [:]
        while let (name, value) = nextAttribute() {
            guard result.count < 64, name.count <= 256, value.count <= 4096 else { continue }
            result[String(decoding: name, as: UTF8.self)] = Self.decodeEntities(String(decoding: value, as: UTF8.self))
        }
        return result
    }

    /// Skips the attributes of the current tag. Returns false for an empty element such as `<vertices/>`.
    mutating func enterElement() -> Bool {
        while nextAttribute() != nil {}
        return !isSelfClosing
    }

    private static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        return [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&amp;", "&")]
            .reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    @inline(__always)
    private mutating func readName() -> Bytes {
        var start = p
        while p < end {
            let c = base[p]
            if c <= 0x20 || c == 0x3D || c == 0x3E || c == 0x2F { break }
            if c == 0x3A { start = p + 1 }
            p += 1
        }
        if p == start, p < end, base[p] == 0x3D { p += 1 } // Always make progress on bad input.
        return Bytes(start: base + start, count: max(0, p - start))
    }

    private func starts(_ text: StaticString) -> Bool {
        end - p >= text.utf8CodeUnitCount && memcmp(base + p, text.utf8Start, text.utf8CodeUnitCount) == 0
    }

    private mutating func skip(past text: StaticString) {
        guard let hit = memmem(base + p, end - p, text.utf8Start, text.utf8CodeUnitCount) else { p = end; return }
        p = base.distance(to: hit.assumingMemoryBound(to: UInt8.self)) + text.utf8CodeUnitCount
    }
}

extension UnsafeBufferPointer where Element == UInt8 {
    @inline(__always)
    func equals(_ text: StaticString) -> Bool {
        count == text.utf8CodeUnitCount && memcmp(baseAddress!, text.utf8Start, count) == 0
    }

    @inline(__always)
    var intValue: Int? {
        var first = 0, last = count
        while first < last, self[first] <= 0x20 { first += 1 }
        while first < last, self[last - 1] <= 0x20 { last -= 1 }
        guard first < last, last - first < 18 else { return nil }
        var value = 0
        for i in first..<last {
            let c = self[i]
            guard c >= 0x30, c <= 0x39 else { return nil }
            value = value * 10 + Int(c - 0x30)
        }
        return value
    }

    @inline(__always)
    var floatValue: Float {
        var i = 0
        var negative = false
        while i < count, self[i] <= 0x20 { i += 1 }
        if i < count, self[i] == 0x2D || self[i] == 0x2B { negative = self[i] == 0x2D; i += 1 }
        var mantissa: UInt64 = 0
        var exponent = 0
        var seenDot = false
        while i < count {
            let c = self[i]
            if c >= 0x30, c <= 0x39 {
                if mantissa < 100_000_000_000_000_000 {
                    mantissa = mantissa * 10 + UInt64(c - 0x30)
                    if seenDot { exponent -= 1 }
                } else if !seenDot {
                    exponent += 1
                }
            } else if c == 0x2E {
                seenDot = true
            } else {
                break
            }
            i += 1
        }
        if i < count, self[i] == 0x65 || self[i] == 0x45 {
            i += 1
            var down = false
            if i < count, self[i] == 0x2D || self[i] == 0x2B { down = self[i] == 0x2D; i += 1 }
            var e = 0
            while i < count, self[i] >= 0x30, self[i] <= 0x39, e < 1000 { e = e * 10 + Int(self[i] - 0x30); i += 1 }
            exponent += down ? -e : e
        }
        var value = Double(mantissa)
        if exponent < 0 {
            value = -exponent < powersOfTen.count ? value / powersOfTen[-exponent] : 0
        } else if exponent > 0 {
            value = exponent < powersOfTen.count ? value * powersOfTen[exponent] : 0
        }
        let result = Float(negative ? -value : value)
        return result.isFinite ? result : 0
    }
}

private let powersOfTen: [Double] = (0...60).map { pow(10, Double($0)) }
