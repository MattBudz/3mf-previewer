import Foundation
import simd

/// One mesh placed in the scene.
struct PlacedMesh {
    let object: ParsedObject
    let model: ParsedModel
    let transform: simd_float4x4
    let baseColor: UInt32?
    let plate: Int
}

/// Reads a 3MF file and resolves it into a flat list of colored, placed meshes.
final class ThreeMFPackage {
    /// Real settings files are far smaller than this.
    private static let maxSettingsSize = 8_000_000
    private static let maxImageSize = 20_000_000
    private static let maxModelFiles = 10_000

    private let archive: ZipArchive
    private var settings = SlicerSettings()

    init(url: URL) throws {
        archive = try ZipArchive(url: url)
    }

    // MARK: - Embedded image

    /// Prefers the plate image from the slicer because it shows the model itself.
    /// The declared package thumbnail is often a small marketing photo.
    func embeddedImage() -> Data? {
        let names = ["Metadata/plate_1.png", relationshipTarget("/metadata/thumbnail"), "Metadata/thumbnail.png"]
        for name in names.compactMap({ $0 }) {
            if let image = try? archive.read(name, maxSize: Self.maxImageSize), !image.isEmpty { return image }
        }
        return nil
    }

    /// The target of the first package relationship whose type ends with the given text.
    private func relationshipTarget(_ typeSuffix: String) -> String? {
        guard let data = readSettings("_rels/.rels") else { return nil }
        return data.withUnsafeBytes { raw in
            var xml = XMLScanner(raw.bindMemory(to: UInt8.self))
            while xml.nextTag() {
                guard !xml.isClosing, xml.name.equals("Relationship") else { continue }
                let a = xml.attributes()
                if let type = a["Type"], type.hasSuffix(typeSuffix), let target = a["Target"] { return target }
            }
            return nil
        }
    }

    private func readSettings(_ name: String) -> Data? {
        guard let data = try? archive.read(name, maxSize: Self.maxSettingsSize), !data.isEmpty else { return nil }
        return data
    }

    // MARK: - Meshes

    /// Throws `tooLarge` if the model files together need more than `maxModelSize` bytes uncompressed.
    func meshes(maxModelSize: Int) throws -> [PlacedMesh] {
        settings = SlicerSettings(modelSettings: readSettings("Metadata/model_settings.config"),
                                  projectSettings: readSettings("Metadata/project_settings.config"))

        let rootPath = Self.normalize(relationshipTarget("/3dmodel") ?? "3D/3dmodel.model")
        guard archive.entry(rootPath) != nil else { throw ThreeMFError.corrupt("no model file") }
        let models = try loadModels(rootPath, maxSize: maxModelSize)
        guard let root = models[rootPath] else { throw ThreeMFError.noGeometry }

        var result: [PlacedMesh] = []
        var visits = 0
        let placedTriangles = Budget(20_000_000)

        func place(_ id: Int, in path: String, _ transform: simd_float4x4, part: SlicerSettings.Part?,
                   settingsID: Int?, plate: Int, depth: Int) throws {
            // Limits stop files that reference components recursively.
            visits += 1
            guard depth < 16, visits < 50_000 else { throw ThreeMFError.tooLarge }
            guard let model = models[path], let object = model.objects[id] else { return }
            // Slicers store modifiers and support blockers as type "other".
            guard object.type == "model" || object.type == "surface" else { return }

            if !object.triangles.isEmpty {
                // Points count too, because every placement reads all of them to find the model size.
                try placedTriangles.spend(max(object.triangleCount, object.positions.count / 3))
                let extruder = part?.extruder ?? settingsID.flatMap { settings.objects[$0]?.extruder }
                result.append(PlacedMesh(object: object, model: model, transform: transform,
                                         baseColor: extruder.flatMap(settings.color), plate: plate))
            }
            for component in object.components {
                let componentPart = part ?? settingsID.flatMap { settings.objects[$0]?.parts[component.objectID] }
                if let componentPart, !componentPart.isVisible { continue }
                try place(component.objectID, in: component.path.map(Self.normalize) ?? path,
                          transform * component.transform, part: componentPart, settingsID: settingsID,
                          plate: plate, depth: depth + 1)
            }
        }

        let unit = simd_float4x4(diagonal: SIMD4(SIMD3(repeating: root.unitInMillimeters), 1))
        var instanceCount: [Int: Int] = [:]
        for item in root.items {
            let instance = instanceCount[item.objectID, default: 0]
            instanceCount[item.objectID] = instance + 1
            let plate = settings.plates[.init(object: item.objectID, instance: instance)] ?? 0
            try place(item.objectID, in: item.path.map(Self.normalize) ?? rootPath, unit * item.transform,
                      part: nil, settingsID: item.objectID, plate: plate, depth: 0)
        }
        guard !result.isEmpty else { throw ThreeMFError.noGeometry }
        return result
    }

    func color(_ source: ColorSource, of mesh: PlacedMesh) -> UInt32 {
        switch source {
        case .filament(let slot):
            return settings.color(slot) ?? mesh.baseColor ?? defaultColor
        case .property(let group, let index):
            if let colors = mesh.model.colorGroups[group], colors.indices.contains(index) { return colors[index] }
            return mesh.baseColor ?? defaultColor
        case .inherited:
            if case .property = mesh.object.color { return color(mesh.object.color, of: mesh) }
            return mesh.baseColor ?? defaultColor
        }
    }

    /// Loads the root model, then every model file it references. Referenced files load in parallel.
    private func loadModels(_ rootPath: String, maxSize: Int) throws -> [String: ParsedModel] {
        var models: [String: ParsedModel] = [:]
        var pending = [rootPath]
        var budget = maxSize
        let limits = ParseLimits()
        while !pending.isEmpty {
            guard models.count + pending.count <= Self.maxModelFiles else { throw ThreeMFError.tooLarge }
            // Count every read. Paths that differ only in case can name the same entry many times.
            for path in pending {
                let size = archive.entry(path)?.size ?? 0
                guard size <= budget else { throw ThreeMFError.tooLarge }
                budget -= size
            }
            var results = [Result<ParsedModel?, Error>](repeating: .success(nil), count: pending.count)
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: pending.count) { i in
                let result = Result { try archive.read(pending[i]).map { try ModelParser.parse($0, limits: limits) } }
                lock.withLock { results[i] = result }
            }
            var referenced = Set<String>()
            for (path, result) in zip(pending, results) {
                let model = try result.get() ?? ParsedModel()
                models[path] = model
                referenced.formUnion(model.items.compactMap(\.path))
                for object in model.objects.values { referenced.formUnion(object.components.compactMap(\.path)) }
            }
            pending = Set(referenced.map(Self.normalize)).filter { models[$0] == nil }
        }
        return models
    }

    private static func normalize(_ path: String) -> String {
        path.hasPrefix("/") ? String(path.dropFirst()) : path
    }
}

/// Settings that Bambu Studio and OrcaSlicer add to the package: filament colors, part types and plates.
struct SlicerSettings {
    struct Part {
        var subtype = "normal_part"
        var extruder: Int?
        var isVisible: Bool { subtype == "normal_part" }
    }

    struct Object {
        var extruder: Int?
        var parts: [Int: Part] = [:]
    }

    struct Instance: Hashable {
        var object: Int
        var instance: Int
    }

    var filamentColors: [UInt32] = []
    var objects: [Int: Object] = [:]
    var plates: [Instance: Int] = [:]

    init() {}

    init(modelSettings: Data?, projectSettings: Data?) {
        if let projectSettings,
           let json = try? JSONSerialization.jsonObject(with: projectSettings) as? [String: Any],
           let colors = json["filament_colour"] as? [String] {
            filamentColors = colors.map { parseHexColor($0) ?? defaultColor }
        }
        if let modelSettings, !modelSettings.isEmpty { parse(modelSettings) }
    }

    func color(_ slot: Int) -> UInt32? {
        filamentColors.indices.contains(slot - 1) ? filamentColors[slot - 1] : nil
    }

    private mutating func parse(_ data: Data) {
        data.withUnsafeBytes { raw in
            var xml = XMLScanner(raw.bindMemory(to: UInt8.self))
            var objectID: Int?, partID: Int?
            var plate = 0
            var instance: Instance?

            while xml.nextTag() {
                let closing = xml.isClosing
                if xml.name.equals("object") {
                    objectID = closing ? nil : xml.attributes()["id"].flatMap { Int($0) }
                    if let objectID { objects[objectID] = Object() }
                } else if xml.name.equals("part") {
                    let a = closing ? [:] : xml.attributes()
                    partID = a["id"].flatMap { Int($0) }
                    if let objectID, let partID {
                        objects[objectID]?.parts[partID] = Part(subtype: a["subtype"] ?? "normal_part")
                    }
                } else if xml.name.equals("plate"), !closing {
                    plate += 1
                } else if xml.name.equals("model_instance") {
                    if closing, let instance { plates[instance] = plate }
                    instance = closing ? nil : Instance(object: -1, instance: 0)
                } else if xml.name.equals("metadata"), !closing {
                    let a = xml.attributes()
                    guard let key = a["key"], let value = a["value"].flatMap({ Int($0) }) else { continue }
                    if key == "extruder", value > 0, let objectID {
                        if let partID {
                            objects[objectID]?.parts[partID]?.extruder = value
                        } else {
                            objects[objectID]?.extruder = value
                        }
                    } else if key == "object_id" {
                        instance?.object = value
                    } else if key == "instance_id" {
                        instance?.instance = value
                    }
                }
            }
        }
    }
}
