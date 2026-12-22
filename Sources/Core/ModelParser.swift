import Foundation
import simd

/// Where the color of a triangle comes from.
enum ColorSource: Hashable {
    case inherited
    case filament(Int)                   // 1-based slot, from slicer color painting
    case property(group: Int, index: Int) // 3MF color group or base material
}

final class ParsedObject {
    struct Component {
        let objectID: Int
        let path: String?
        let transform: simd_float4x4
    }

    var type = "model"
    var color = ColorSource.inherited
    var positions: [SIMD3<Float>] = []
    var triangles: [ColorSource: [UInt32]] = [:]
    var components: [Component] = []
    var triangleCount: Int { triangles.values.reduce(0) { $0 + $1.count / 3 } }
}

/// The content of one `.model` file inside the package.
final class ParsedModel {
    struct Item {
        let objectID: Int
        let path: String?
        let transform: simd_float4x4
    }

    var unitInMillimeters: Float = 1
    var objects: [Int: ParsedObject] = [:]
    var colorGroups: [Int: [UInt32]] = [:] // RGBA values
    var items: [Item] = []
}

/// What one file may contain in total. The largest real models have a few million triangles.
/// Threads that parse the same file share these limits.
struct ParseLimits {
    let triangles = Budget(10_000_000)
    let points = Budget(10_000_000)
    let elements = Budget(1_000_000) // Objects, components, build items and colors.
}

final class Budget {
    private let lock = NSLock()
    private var remaining: Int

    init(_ limit: Int) { remaining = limit }

    func spend(_ count: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        guard count <= remaining else { throw ThreeMFError.tooLarge }
        remaining -= count
    }
}

enum ModelParser {
    /// Threads report to the shared limits in batches, so that they rarely wait for each other.
    private static let batch = 10_000

    static func parse(_ data: Data, limits: ParseLimits) throws -> ParsedModel {
        let model = ParsedModel()
        guard !data.isEmpty else { return model }
        try data.withUnsafeBytes { raw in
            var xml = XMLScanner(raw.bindMemory(to: UInt8.self))
            var object = ParsedObject()
            var groupID: Int?

            while xml.nextTag() {
                if xml.isClosing { continue }
                if xml.name.equals("vertices") {
                    // Triangles are checked against the first vertex list, so it must never be replaced.
                    if object.positions.isEmpty { try parseVertices(&xml, into: object, limits: limits) }
                } else if xml.name.equals("triangles") {
                    try parseTriangles(&xml, into: object, limits: limits)
                } else if xml.name.equals("object") {
                    try limits.elements.spend(1)
                    let a = xml.attributes()
                    object = ParsedObject()
                    object.type = a["type"] ?? "model"
                    if let group = a["pid"].flatMap({ Int($0) }) {
                        object.color = .property(group: group, index: a["pindex"].flatMap { Int($0) } ?? 0)
                    }
                    if let id = a["id"].flatMap({ Int($0) }) { model.objects[id] = object }
                } else if xml.name.equals("component") {
                    try limits.elements.spend(1)
                    let a = xml.attributes()
                    if let id = a["objectid"].flatMap({ Int($0) }) {
                        object.components.append(.init(objectID: id, path: a["path"], transform: matrix(a["transform"])))
                    }
                } else if xml.name.equals("item") {
                    try limits.elements.spend(1)
                    let a = xml.attributes()
                    if let id = a["objectid"].flatMap({ Int($0) }) {
                        model.items.append(.init(objectID: id, path: a["path"], transform: matrix(a["transform"])))
                    }
                } else if xml.name.equals("basematerials") || xml.name.equals("colorgroup") {
                    try limits.elements.spend(1)
                    groupID = xml.attributes()["id"].flatMap { Int($0) }
                    if let groupID { model.colorGroups[groupID] = [] }
                } else if xml.name.equals("base") || xml.name.equals("color") {
                    try limits.elements.spend(1)
                    let a = xml.attributes()
                    if let groupID, let text = a["displaycolor"] ?? a["color"] {
                        model.colorGroups[groupID]?.append(parseHexColor(text) ?? defaultColor)
                    }
                } else if xml.name.equals("model") {
                    switch xml.attributes()["unit"] {
                    case "micron": model.unitInMillimeters = 0.001
                    case "centimeter": model.unitInMillimeters = 10
                    case "inch": model.unitInMillimeters = 25.4
                    case "foot": model.unitInMillimeters = 304.8
                    case "meter": model.unitInMillimeters = 1000
                    default: break
                    }
                }
            }
        }
        return model
    }

    private static func parseVertices(_ xml: inout XMLScanner, into object: ParsedObject,
                                      limits: ParseLimits) throws {
        guard xml.enterElement() else { return }
        var positions: [SIMD3<Float>] = []
        while xml.nextTag() {
            if xml.name.equals("vertices") { break }
            guard !xml.isClosing, xml.name.equals("vertex") else { continue }
            var v = SIMD3<Float>()
            while let (name, value) = xml.nextAttribute() {
                guard name.count == 1 else { continue }
                switch name[0] {
                case 0x78: v.x = value.floatValue
                case 0x79: v.y = value.floatValue
                case 0x7A: v.z = value.floatValue
                default: break
                }
            }
            positions.append(v)
            if positions.count % batch == 0 { try limits.points.spend(batch) }
        }
        try limits.points.spend(positions.count % batch)
        object.positions = positions
    }

    private static func parseTriangles(_ xml: inout XMLScanner, into object: ParsedObject,
                                       limits: ParseLimits) throws {
        guard xml.enterElement() else { return }
        let vertexCount = object.positions.count
        var currentSource = ColorSource.inherited
        var current: [UInt32] = []
        var unspent = 0

        func add(_ a: UInt32, _ b: UInt32, _ c: UInt32) throws {
            current.append(a); current.append(b); current.append(c)
            unspent += 1
            if unspent == batch {
                try limits.triangles.spend(unspent)
                unspent = 0
            }
        }

        func select(_ source: ColorSource) throws {
            guard source != currentSource else { return }
            if object.triangles[source] == nil { try limits.elements.spend(1) }
            object.triangles[currentSource] = current
            current = []
            swap(&current, &object.triangles[source, default: []])
            currentSource = source
        }

        while xml.nextTag() {
            if xml.name.equals("triangles") { break }
            guard !xml.isClosing, xml.name.equals("triangle") else { continue }
            var a = -1, b = -1, c = -1
            var group: Int?, index: Int?
            var paint: XMLScanner.Bytes?
            while let (name, value) = xml.nextAttribute() {
                if name.count == 2, name[0] == 0x76 {
                    let i = value.intValue ?? -1
                    switch name[1] {
                    case 0x31: a = i
                    case 0x32: b = i
                    case 0x33: c = i
                    default: break
                    }
                } else if name.equals("paint_color") || name.equals("mmu_segmentation") {
                    paint = value
                } else if name.equals("pid") {
                    group = value.intValue
                } else if name.equals("p1") {
                    index = value.intValue
                }
            }
            guard a >= 0, b >= 0, c >= 0, max(a, b, c) < vertexCount else { continue }

            if let paint, paint.count > 0 {
                var painter = PaintDecoder(code: paint)
                try painter.decode((UInt32(a), UInt32(b), UInt32(c)), positions: &object.positions) { slot, t in
                    try select(slot == 0 ? .inherited : .filament(slot))
                    try add(t.0, t.1, t.2)
                }
                continue
            }
            if let index {
                if let group {
                    try select(.property(group: group, index: index))
                } else if case .property(let objectGroup, _) = object.color {
                    try select(.property(group: objectGroup, index: index))
                } else {
                    try select(.inherited)
                }
            } else {
                try select(.inherited)
            }
            try add(UInt32(a), UInt32(b), UInt32(c))
        }
        try limits.triangles.spend(unspent)
        object.triangles[currentSource] = current
        collapseUnusedPoints(of: object)
    }

    /// Moves points that no triangle uses onto a used point. Otherwise they would affect the model size.
    private static func collapseUnusedPoints(of object: ParsedObject) {
        guard let anchor = object.triangles.values.first(where: { !$0.isEmpty })?[0] else { return }
        var isUsed = [Bool](repeating: false, count: object.positions.count)
        for indices in object.triangles.values {
            for i in indices { isUsed[Int(i)] = true }
        }
        let position = object.positions[Int(anchor)]
        for i in isUsed.indices where !isUsed[i] { object.positions[i] = position }
    }

    /// 3MF stores a 4x3 matrix for row vectors, so each stored row becomes a simd column.
    private static func matrix(_ text: String?) -> simd_float4x4 {
        guard let text else { return matrix_identity_float4x4 }
        let v = text.split(whereSeparator: \.isWhitespace).compactMap { Float($0) }
        guard v.count == 12, v.allSatisfy(\.isFinite) else { return matrix_identity_float4x4 }
        return simd_float4x4(columns: (SIMD4(v[0], v[1], v[2], 0), SIMD4(v[3], v[4], v[5], 0),
                                       SIMD4(v[6], v[7], v[8], 0), SIMD4(v[9], v[10], v[11], 1)))
    }
}

/// Decodes the color painting format shared by PrusaSlicer, Bambu Studio and OrcaSlicer.
/// The hex string is a tree, read from its last character. The low 2 bits of each digit give the
/// number of split sides. The high 2 bits give the special side (split) or the filament slot (leaf).
private struct PaintDecoder {
    private let code: XMLScanner.Bytes
    private var position: Int

    init(code: XMLScanner.Bytes) {
        self.code = code
        position = code.count
    }

    private mutating func nextDigit() -> Int {
        guard position > 0 else { return 0 }
        position -= 1
        let c = Int(code[position])
        switch c {
        case 0x30...0x39: return c - 0x30
        case 0x41...0x46: return c - 0x41 + 10
        case 0x61...0x66: return c - 0x61 + 10
        default: return 0
        }
    }

    typealias Triangle = (UInt32, UInt32, UInt32)

    mutating func decode(_ t: Triangle, positions: inout [SIMD3<Float>], depth: Int = 0,
                         emit: (Int, Triangle) throws -> Void) rethrows {
        let digit = nextDigit()
        let splitSides = digit & 3
        let high = digit >> 2

        if splitSides == 0 || depth > 24 {
            var slot = high
            if high == 3 {
                var next = nextDigit()
                slot = 3
                while next == 15, position > 0 { slot += 15; next = nextDigit() }
                slot += next
            }
            try emit(slot, t)
            return
        }

        func midpoint(_ a: UInt32, _ b: UInt32) -> UInt32 {
            positions.append((positions[Int(a)] + positions[Int(b)]) / 2)
            return UInt32(positions.count - 1)
        }

        let v: Triangle
        switch high {
        case 1: v = (t.1, t.2, t.0)
        case 2: v = (t.2, t.0, t.1)
        default: v = t
        }

        let children: [Triangle]
        switch splitSides {
        case 1:
            let m = midpoint(v.1, v.2)
            children = [(v.0, v.1, m), (m, v.2, v.0)]
        case 2:
            let m01 = midpoint(v.0, v.1), m20 = midpoint(v.2, v.0)
            children = [(v.0, m01, m20), (m01, v.1, m20), (v.1, v.2, m20)]
        default:
            let m01 = midpoint(v.0, v.1), m12 = midpoint(v.1, v.2), m20 = midpoint(v.2, v.0)
            children = [(v.0, m01, m20), (m01, v.1, m12), (m12, v.2, m20), (m01, m12, m20)]
        }
        for child in children.reversed() {
            try decode(child, positions: &positions, depth: depth + 1, emit: emit)
        }
    }
}

let defaultColor: UInt32 = 0xB8BEC6FF

/// Parses "#RRGGBB" or "#RRGGBBAA".
func parseHexColor(_ text: String) -> UInt32? {
    guard text.hasPrefix("#"), let value = UInt32(text.dropFirst(), radix: 16) else { return nil }
    switch text.count {
    case 7: return value << 8 | 0xFF
    case 9: return value
    default: return nil
    }
}
