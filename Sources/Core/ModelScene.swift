import AppKit
import SceneKit
import simd

/// Builds the SceneKit scene for a 3MF file and keeps the camera fitted to it.
final class ModelScene {
    let scene = SCNScene()
    let cameraNode = SCNNode()
    private(set) var triangleCount = 0
    private var halfSize = SIMD3<Float>(repeating: 1)
    var radius: Float { simd_length(halfSize) }

    init(url: URL, maxModelSize: Int = ZipArchive.maxEntrySize, showsGrid: Bool = true) throws {
        let package = try ThreeMFPackage(url: url)
        let meshes = try package.meshes(maxModelSize: maxModelSize)

        let layout = try Self.layoutPlates(meshes, showsGrid: showsGrid)
        let root = SCNNode()
        var geometries: [GeometryKey: SCNGeometry] = [:]
        var sources: [ObjectIdentifier: SCNGeometrySource] = [:]
        var materials: [UInt32: SCNMaterial] = [:]
        let palette = Self.palette(for: meshes, in: package)

        for mesh in meshes {
            let key = GeometryKey(object: ObjectIdentifier(mesh.object), color: mesh.baseColor)
            if geometries[key] == nil {
                let source = sources[key.object] ?? Self.vertexSource(mesh.object.positions)
                sources[key.object] = source
                var elements: [SCNGeometryElement] = []
                var elementMaterials: [SCNMaterial] = []
                var indicesByColor: [UInt32: [UInt32]] = [:]
                for (source, indices) in mesh.object.triangles where !indices.isEmpty {
                    indicesByColor[palette.reduce(package.color(source, of: mesh)), default: []] += indices
                }
                for (color, indices) in indicesByColor {
                    let material = materials[color] ?? Self.material(color)
                    materials[color] = material
                    elements.append(Self.element(indices))
                    elementMaterials.append(material)
                }
                let geometry = SCNGeometry(sources: [source], elements: elements)
                geometry.materials = elementMaterials
                geometries[key] = geometry
            }
            triangleCount += mesh.object.triangleCount

            let node = SCNNode(geometry: geometries[key])
            var transform = mesh.transform
            transform.columns.3 += SIMD4(layout.offset[mesh.plate] ?? .zero, 0)
            node.simdTransform = transform
            root.addChildNode(node)
        }
        guard triangleCount > 0 else { throw ThreeMFError.noGeometry }
        let gridGeometry = Self.grid(layout.grid)
        for center in layout.gridCenters {
            let grid = SCNNode(geometry: gridGeometry)
            grid.simdPosition = center
            root.addChildNode(grid)
        }

        halfSize = max((layout.max - layout.min) / 2, SIMD3(repeating: 0.01))
        root.simdPosition = -(layout.min + layout.max) / 2
        let upright = SCNNode() // 3MF is Z-up. SceneKit is Y-up.
        upright.simdOrientation = simd_quatf(angle: -.pi / 2, axis: SIMD3(1, 0, 0))
        upright.addChildNode(root)
        scene.rootNode.addChildNode(upright)

        let camera = SCNCamera()
        camera.fieldOfView = 30
        cameraNode.camera = camera
        scene.rootNode.addChildNode(cameraNode)
        fitCamera(aspect: 1)
    }

    /// Moves the camera so that the whole model fits a view with the given width-to-height ratio.
    func fitCamera(aspect: Float) {
        guard aspect > 0, aspect.isFinite, let camera = cameraNode.camera else { return }
        // Look from the front left and above, as slicers do.
        let rotation = simd_quatf(angle: -40 * .pi / 180, axis: SIMD3(0, 1, 0))
            * simd_quatf(angle: -30 * .pi / 180, axis: SIMD3(1, 0, 0))
        let tanY = tan(Float(camera.fieldOfView) * .pi / 360)
        let tanX = tanY * aspect
        var distance: Float = 0
        for corner in 0..<8 {
            let p = SIMD3<Float>(corner & 1 == 0 ? -halfSize.x : halfSize.x,
                                 corner & 2 == 0 ? -halfSize.z : halfSize.z,
                                 corner & 4 == 0 ? -halfSize.y : halfSize.y)
            let v = rotation.inverse.act(p)
            distance = max(distance, abs(v.x) / tanX + v.z, abs(v.y) / tanY + v.z)
        }
        distance *= 1.06
        cameraNode.simdOrientation = rotation
        cameraNode.simdPosition = rotation.act(SIMD3(0, 0, distance))
        camera.zNear = Double(radius / 100)
        camera.zFar = Double(distance + radius * 20)
    }

    func image(size: CGSize) -> NSImage {
        let renderer = SCNRenderer(device: nil, options: nil)
        renderer.scene = scene
        renderer.pointOfView = cameraNode
        fitCamera(aspect: Float(size.width / size.height))
        return renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
    }

    // MARK: - Building blocks

    private struct GeometryKey: Hashable {
        let object: ObjectIdentifier
        let color: UInt32?
    }

    /// Lowers the color precision until at most 256 colors remain. Each color is drawn separately,
    /// so files with one color per triangle would otherwise be very slow.
    private struct Palette {
        var bits: UInt32 = 8

        func reduce(_ rgba: UInt32) -> UInt32 {
            if bits == 8 { return rgba | 0xFF } // Transparency is not shown.
            let kept = (0xFF << (8 - bits)) & 0xFF as UInt32
            let middle = 1 << (7 - bits) as UInt32
            return (rgba & (kept * 0x0101_0100)) | (middle * 0x0101_0100) | 0xFF
        }
    }

    private static func palette(for meshes: [PlacedMesh], in package: ThreeMFPackage) -> Palette {
        var colors = Set<UInt32>()
        for mesh in meshes {
            for source in mesh.object.triangles.keys { colors.insert(package.color(source, of: mesh)) }
        }
        var palette = Palette()
        for bits in [8, 5, 4, 3, 2] as [UInt32] {
            palette.bits = bits
            if Set(colors.map(palette.reduce)).count <= 256 { break }
        }
        return palette
    }

    private static func vertexSource(_ positions: [SIMD3<Float>]) -> SCNGeometrySource {
        SCNGeometrySource(data: positions.withUnsafeBytes { Data($0) }, semantic: .vertex,
                          vectorCount: positions.count, usesFloatComponents: true, componentsPerVector: 3,
                          bytesPerComponent: 4, dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride)
    }

    private static func element(_ indices: [UInt32]) -> SCNGeometryElement {
        SCNGeometryElement(data: indices.withUnsafeBytes { Data($0) }, primitiveType: .triangles,
                           primitiveCount: indices.count / 3, bytesPerIndex: 4)
    }

    /// Computes flat normals and lighting on the GPU. This needs no normal data, so large models
    /// use much less memory. The light follows the camera, so no side of the model is ever dark.
    private static let shading = """
    float3 n = cross(dfdx(_surface.position), dfdy(_surface.position));
    n = n / max(length(n), 1e-20);
    if (dot(n, _surface.position) > 0.0) { n = -n; }
    float key = max(dot(n, normalize(float3(-0.45, 0.75, 0.6))), 0.0);
    float fill = max(dot(n, normalize(float3(0.8, 0.1, 0.5))), 0.0);
    float edge = pow(1.0 - abs(dot(n, normalize(_surface.position))), 3.0);
    float lift = 0.015 + 0.045 * key + 0.1 * edge; // Keeps black filament visible in dark mode.
    _output.color.rgb = _output.color.rgb * (0.2 + 0.65 * key + 0.15 * fill) + lift;
    """

    private static func material(_ rgba: UInt32) -> SCNMaterial {
        // Lift very dark colors a little. Shading is invisible on pure black.
        func channel(_ shift: UInt32) -> CGFloat { 0.13 + 0.87 * CGFloat(rgba >> shift & 0xFF) / 255 }
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.isDoubleSided = true
        material.diffuse.contents = NSColor(srgbRed: channel(24), green: channel(16), blue: channel(8), alpha: 1)
        material.shaderModifiers = [.fragment: shading]
        return material
    }

    private struct Layout {
        var offset: [Int: SIMD3<Float>] = [:]
        var min = SIMD3<Float>(repeating: .infinity)
        var max = SIMD3<Float>(repeating: -.infinity)
        var grid = Grid(step: 1, columns: 1, rows: 1)
        var gridCenters: [SIMD3<Float>] = []
    }

    private struct Grid {
        var step: Float
        var columns: Int
        var rows: Int
        var size: SIMD3<Float> { SIMD3(Float(columns), Float(rows), 0) * step }

        /// Uses 1, 2 or 5 times a power of ten, so that the grid has at most 16 cells per side plus a border.
        init(covering size: SIMD3<Float>) {
            let largest = Swift.max(size.x, size.y, 0.001)
            let power = pow(10, floor(log10(largest / 16)))
            let step = [1, 2, 5, 10].map { $0 * power }.first { largest / $0 <= 16 } ?? largest
            self.init(step: step, columns: Int((size.x / step).rounded(.up)) + 2,
                      rows: Int((size.y / step).rounded(.up)) + 2)
        }

        init(step: Float, columns: Int, rows: Int) {
            self.step = step
            self.columns = columns
            self.rows = rows
        }
    }

    /// Slicers put plates far apart. This moves them close together so that the models look large.
    private static func layoutPlates(_ meshes: [PlacedMesh], showsGrid: Bool) throws -> Layout {
        typealias Box = (min: SIMD3<Float>, max: SIMD3<Float>)
        var layout = Layout()
        var boxes: [Int: Box] = [:]
        for mesh in meshes {
            var box = boxes[mesh.plate] ?? (layout.min, layout.max)
            for p in mesh.object.positions {
                let v = mesh.transform * SIMD4(p, 1)
                let w = SIMD3(v.x, v.y, v.z)
                box = (simd_min(box.min, w), simd_max(box.max, w))
            }
            boxes[mesh.plate] = box
        }

        let largest = boxes.values.reduce(SIMD3<Float>()) { simd_max($0, $1.max - $1.min) }
        // Extreme coordinates overflow to infinity. The limit is 1,000 km, in millimeters.
        guard boxes.values.allSatisfy({ simd_reduce_max(simd_max(simd_abs($0.min), simd_abs($0.max))) < 1e9 }) else {
            throw ThreeMFError.corrupt("coordinates out of range")
        }
        layout.grid = Grid(covering: largest)
        let cellSize = showsGrid ? layout.grid.size : largest
        let gap = max(largest.x, largest.y) * 0.08
        let columns = Int(Double(boxes.count).squareRoot().rounded(.up))
        for (i, plate) in boxes.keys.sorted().enumerated() {
            guard let box = boxes[plate] else { continue }
            let cell = SIMD3(Float(i % columns) * (cellSize.x + gap), -Float(i / columns) * (cellSize.y + gap), 0)
            let center = (box.min + box.max) / 2
            let move = cell - SIMD3(center.x, center.y, box.min.z)
            layout.offset[plate] = move
            layout.min = simd_min(layout.min, box.min + move)
            layout.max = simd_max(layout.max, box.max + move)
            if showsGrid {
                // Slightly below the model, so that flat bottoms do not flicker.
                layout.gridCenters.append(cell - SIMD3(0, 0, layout.grid.step * 0.02))
                layout.min = simd_min(layout.min, cell - cellSize / 2)
                layout.max = simd_max(layout.max, cell + cellSize / 2)
            }
        }
        return layout
    }

    private static func grid(_ grid: Grid) -> SCNGeometry {
        let half = grid.size / 2
        var points: [SIMD3<Float>] = []
        for i in 0...grid.columns {
            let x = Float(i) * grid.step - half.x
            points += [SIMD3(x, -half.y, 0), SIMD3(x, half.y, 0)]
        }
        for i in 0...grid.rows {
            let y = Float(i) * grid.step - half.y
            points += [SIMD3(-half.x, y, 0), SIMD3(half.x, y, 0)]
        }
        let indices = (0..<UInt32(points.count)).map { $0 }
        let lines = SCNGeometryElement(data: indices.withUnsafeBytes { Data($0) }, primitiveType: .line,
                                       primitiveCount: indices.count / 2, bytesPerIndex: 4)
        let geometry = SCNGeometry(sources: [vertexSource(points)], elements: [lines])
        // This gray is equally subtle on light and dark backgrounds.
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = NSColor(white: 0.38, alpha: 1)
        material.transparency = 0.45
        material.writesToDepthBuffer = false
        geometry.materials = [material]
        return geometry
    }
}
