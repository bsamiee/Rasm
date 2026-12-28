internal import Algorithms
internal import Concurrency
internal import Foundation
internal import Materials
internal import Rendering
internal import USDKit
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

private struct UsdBinding {
    let address: String
    let isStronger: Bool
}

private struct UsdVisit {
    let prim: USDPrim
    let group: ModelGroup.ID
    var transform = matrix_identity_double4x4
    var binding: UsdBinding? = nil
    var isHidden = false
}

private struct UsdPlace {
    let source: String
    let name: String
    let group: ModelGroup.ID
    let transform: simd_double4x4
    let looks: [ModelAssembly.Look]
    let isHidden: Bool
}

private struct UsdModel {
    private static let deepest = 8

    let file: ModelFile
    private(set) var sources: [String: (prim: USDPrim, isColored: Bool)] = [:]
    private(set) var points: [(prim: USDPrim, place: UsdPlace)] = []

    private var placedCount = 0

    init(_ file: ModelFile) { self.file = file }

    // --- [WALKING]

    mutating func places(from start: [UsdVisit], in assembly: inout ModelAssembly, depth: Int = 0) throws(RenderingError) -> [UsdPlace] {
        var (waiting, places): ([UsdVisit], [UsdPlace]) = (start.reversed(), [])
        while let visit = waiting.popLast() {
            try count(1)
            let (prim, name) = (visit.prim, visit.prim.shownName)
            let isShown = !["guide", "proxy"].contains((prim.held("purpose") as USDToken?)?.string)
            let own = prim.transform(at: .earliest).map(\.simd) ?? matrix_identity_double4x4
            let isRestarted = (prim.held("xformOpOrder") as USDArray<USDToken>?)?.contains("!resetXformStack!") ?? false
            let transform = isRestarted ? own : visit.transform * own
            let binding = visit.binding?.isStronger == true ? visit.binding : prim.binding ?? visit.binding
            let isHidden = visit.isHidden || (prim.held("visibility") as USDToken?)?.string == "invisible"
            assembly.losses += prim.transformOperations.contains { operation in operation.timeSamples.count > 1 } || prim.isMoving("points") ? [.animation(name)] : []
            func placed(_ looks: [ModelAssembly.Look]) -> UsdPlace { UsdPlace(source: prim.path.description, name: name, group: visit.group, transform: transform, looks: looks, isHidden: isHidden) }
            switch prim.schema {
            case _ where !isShown: ()
            case "Mesh", "Cube", "Sphere", "Cylinder", "Cone", "Capsule", "Plane", "BasisCurves":
                let look = binding.map { binding in ModelAssembly.Look.material(binding.address) } ?? prim.color.map(ModelAssembly.Look.color) ?? .plain
                sources[prim.path.description] = (prim, binding == nil)
                places.append(placed([look] + prim.subsets.map { subset in subset.binding.map { binding in ModelAssembly.Look.material(binding.address) } ?? look }))
            case "Points": points.append((prim, placed([])))
            case "PointInstancer":
                places += try copies(by: prim, visit: UsdVisit(prim: prim, group: visit.group, transform: transform, binding: binding, isHidden: isHidden), in: &assembly, depth: depth)
            case "Camera": assembly.losses.append(.camera(name))
            case "SkelAnimation": assembly.losses.append(.animation(name))
            case "Skeleton": assembly.losses.append(.attribute("skeleton", of: name))
            case "Material", "Shader", "NodeGraph": ()
            case let kind where prim.hasAPISchema("LightAPI") || kind.hasSuffix("Light"): assembly.losses.append(.light(name))
            case let kind where prim.isSchema("Gprim") || prim.isSchema("Volume") || kind.hasPrefix("ParticleField"): assembly.losses.append(.shape(name, kind: kind))
            case _:
                let children = prim.prototype.isValid ? prim.prototype.children : prim.children
                let group = children.isEmpty ? visit.group : assembly.group(name, in: visit.group)
                waiting.append(contentsOf: children.reversed().map { child in UsdVisit(prim: child, group: group, transform: transform, binding: binding, isHidden: isHidden) })
            }
        }
        return places
    }

    private mutating func count(_ added: Int) throws(RenderingError) {
        placedCount += added
        try RenderingError.require(placedCount <= ModelFile.mostPlaced, .capacity(placedCount, limit: ModelFile.mostPlaced))
    }

    private mutating func copies(by prim: USDPrim, visit: UsdVisit, in assembly: inout ModelAssembly, depth: Int) throws(RenderingError) -> [UsdPlace] {
        let name = prim.shownName
        let targets = depth < Self.deepest && prim.hasRelationship(named: "prototypes") ? prim.relationship(named: "prototypes").targets : []
        let (kinds, moves) = (prim.rows("protoIndices") { (row: Int32) in Int(row) }, prim.rows("positions") { (row: USDValue.Vec3f) in SIMD3<Double>(row.simd) })
        let turns = prim.rows("orientations") { (row: USDValue.Quath) in simd_quatd(row) } + prim.rows("orientationsf") { (row: USDValue.Quatf) in simd_quatd(row) }
        let sizes = prim.rows("scales") { (row: USDValue.Vec3f) in SIMD3<Double>(row.simd) }
        let (names, unseen) = (prim.rows("ids") { (row: Int64) in row }, Set(prim.rows("invisibleIds") { (row: Int64) in row }))
        let isSound = kinds.count == moves.count && !targets.isEmpty
        assembly.losses += isSound ? [] : [.shape(name, kind: "PointInstancer")]
        let group = assembly.group(name, in: visit.group)
        let prototypes = try (isSound ? targets : []).map { target throws(RenderingError) in
            try places(
                from: [UsdVisit(prim: prim.stage.prim(at: target), group: group, binding: visit.binding, isHidden: visit.isHidden)].filter { visit in visit.prim.isValid }, in: &assembly,
                depth: depth + 1)
        }
        try count(kinds.reduce(0) { sum, kind in sum + (prototypes.indices.contains(kind) ? prototypes[kind].count : 0) })
        return kinds.enumerated().filter { copy, kind in prototypes.indices.contains(kind) && !unseen.contains(copy < names.count ? names[copy] : Int64(copy)) }.flatMap { copy, kind in
            let size = copy < sizes.count ? sizes[copy] : .one
            let turn = copy < turns.count ? simd_normalize(turns[copy]) : simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
            let move = simd_double4x4(SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(moves[copy], 1))
            let transform = visit.transform * move * simd_double4x4(turn) * simd_double4x4(diagonal: SIMD4(size, 1))
            return prototypes[kind].map { place in
                UsdPlace(source: place.source, name: place.name, group: place.group, transform: transform * place.transform, looks: place.looks, isHidden: place.isHidden)
            }
        }
    }

    // --- [SURFACES]

    func mesh(at source: String, losses: inout [ModelImport.Loss]) -> PolygonMesh? {
        switch sources[source] {
        case nil: return nil
        case (let prim, let isColored)?:
            let (name, kind) = (prim.shownName, prim.schema)
            let scheme = (prim.held("subdivisionScheme") as USDToken?)?.string ?? "catmullClark"
            losses += kind == "Mesh" && scheme != "none" ? [.shape(name, kind: "subdivision surface, shown as its cage")] : []
            switch kind {
            case "Mesh": return polygons(of: prim, isColored: isColored, losses: &losses)
            case "BasisCurves":
                let isLinear = (prim.held("type") as USDToken?)?.string == "linear"
                losses += isLinear ? [] : [.shape(name, kind: "cubic curves")]
                return isLinear ? lines(of: prim) : nil
            case _: return PolygonMesh.form(kind, of: prim, named: name)
            }
        }
    }

    private func lines(of prim: USDPrim) -> PolygonMesh {
        let places = prim.rows("points") { (row: USDValue.Vec3f) in row.simd }
        let stated = prim.rows("curveVertexCounts") { (row: Int32) in max(Int(row), 0) }
        let counts = stated.reduce(0, +) <= places.count ? stated : []
        let isClosed = (prim.held("wrap") as USDToken?)?.string == "periodic"
        let lines = zip(counts, counts.reductions(0, +)).flatMap { count, start in
            (0..<(isClosed ? count : max(count - 1, 0))).map { step in SIMD2(UInt32(clamping: start + step), UInt32(clamping: start + (step + 1) % max(count, 1))) }
        }
        return PolygonMesh(name: prim.shownName, positions: .single(places), lines: lines)
    }

    private func polygons(of prim: USDPrim, isColored: Bool, losses: inout [ModelImport.Loss]) -> PolygonMesh {
        let name = prim.shownName
        let counts = prim.rows("faceVertexCounts") { (row: Int32) in row }
        let maps = prim.coordinateNames
        losses += maps.dropFirst().map { map in .attribute(String(map.dropFirst("primvars:".count)), of: name) }
        let hasMeshNormals = prim.hasAttribute(named: "primvars:normals")
        var mesh = PolygonMesh(
            name: name, positions: .single(prim.rows("points") { (row: USDValue.Vec3f) in row.simd }), counts: counts.allSatisfy { count in count == 3 } ? [] : counts,
            corners: prim.rows("faceVertexIndices") { (row: Int32) in UInt32(exactly: row) ?? .max })
        mesh.normals = prim.column(hasMeshNormals ? "primvars:normals" : "normals", unless: hasMeshNormals ? .whole : .vertex) { (row: USDValue.Vec3f) in row.simd }
        mesh.coordinates = maps.first.flatMap { map in prim.coordinates(map) }
        let colors = isColored ? prim.column("primvars:displayColor") { (row: USDValue.Vec3f) in SIMD4(row.simd, 1) } : nil
        mesh.colors = colors.flatMap { colors in colors.values.count > 1 ? colors : nil }
        mesh.holes = Set(prim.rows("holeIndices") { (row: Int32) in row })
        mesh.isClockwise = (prim.held("orientation") as USDToken?)?.string == "leftHanded"
        let subsets = prim.subsets
        mesh.slots = subsets.isEmpty ? [] : [UInt32](repeating: 0, count: counts.count)
        subsets.enumerated().forEach { index, subset in subset.rows("indices") { (row: Int32) in Int(row) }.filter(mesh.slots.indices.contains).forEach { face in mesh.slots[face] = UInt32(index + 1) }
        }
        return mesh
    }
}

// --- [PRIMS] ---------------------------------------------------------------------------

extension USDPrim {
    fileprivate var schema: String { (metadata("typeName") as USDToken?)?.string ?? "" }

    fileprivate var shownName: String { (metadata("displayName") as String?).flatMap { name in name.isEmpty ? nil : name } ?? path.name.string }

    fileprivate func held<Value: USDPrim.Attribute.Value>(_ name: String) -> Value? {
        let attribute = attribute(named: USDToken(name))
        return attribute.isValid ? attribute.value(at: .earliest) : nil
    }

    fileprivate func isMoving(_ name: String) -> Bool {
        let attribute = attribute(named: USDToken(name))
        return attribute.isValid && attribute.timeSamples.count > 1
    }

    fileprivate func rows<Held: USDPrim.Attribute.Value & USDValueProtocol, Value>(_ name: String, _ read: (Held) -> Value) -> [Value] { (held(name) as USDArray<Held>?)?.map(read) ?? [] }

    fileprivate func column<Held: USDPrim.Attribute.Value & USDValueProtocol, Value: BitwiseCopyable & Sendable>(
        _ name: String, unless absent: PolygonMesh.Rate = .whole, _ read: (Held) -> Value
    ) -> PolygonMesh.Column<Value>? {
        let values = rows(name, read)
        let stated = values.isEmpty ? nil : (attribute(named: USDToken(name)).metadata("interpolation") as USDToken?)?.string
        let rate: PolygonMesh.Rate =
            switch stated {
            case "constant"?: .whole
            case "uniform"?: .face
            case "vertex"?, "varying"?: .vertex
            case "faceVarying"?: .corner
            case .some, nil: absent
            }
        let chosen = rows("\(name):indices") { (row: Int32) in row }
        return values.isEmpty ? nil : PolygonMesh.Column(values: values, rows: chosen.isEmpty ? nil : chosen, rate: rate)
    }

    fileprivate func coordinates(_ name: String) -> PolygonMesh.Column<SIMD2<Float>>? {
        let single = column(name) { (row: USDValue.Vec2f) in row.simd }
        let half = column(name) { (row: USDValue.Vec2h) in SIMD2<Float>(row.simd) }
        let double = column(name) { (row: USDValue.Vec2d) in SIMD2<Float>(row.simd) }
        return single ?? half ?? double
    }

    fileprivate var binding: UsdBinding? {
        ["material:binding:full", "material:binding"].lazy.compactMap { name in hasRelationship(named: USDToken(name)) ? relationship(named: USDToken(name)) : nil }.compactMap { bound in
            bound.targets.first.map { target in UsdBinding(address: target.description, isStronger: (bound.metadata("bindMaterialAs") as USDToken?)?.string == "strongerThanDescendants") }
        }.first
    }

    fileprivate var subsets: [USDPrim] { children.filter { child in child.schema == "GeomSubset" && child.binding != nil } }

    fileprivate var color: SIMD4<Float>? {
        let colors = rows("primvars:displayColor") { (row: USDValue.Vec3f) in row.simd }
        let opacities = rows("primvars:displayOpacity") { (row: Float) in row }
        return colors.count == 1 ? SIMD4(colors[0], opacities.count == 1 ? opacities[0] : 1) : nil
    }

    fileprivate var coordinateNames: [String] {
        let kinds: [USDPrim.Attribute.ValueType] = [.textureCoordinate2f.array, .textureCoordinate2h.array, .textureCoordinate2d.array, .float2.array]
        let names = authoredAttributes.filter { attribute in attribute.name.string.hasPrefix("primvars:") && kinds.contains(attribute.typeName) }.map(\.name.string)
        return names.filter { name in name == "primvars:st" } + names.filter { name in name != "primvars:st" }
    }
}

extension PolygonMesh {
    fileprivate static func form(_ kind: String, of prim: USDPrim, named name: String) -> Self {
        func number(_ key: String, _ absent: Double) -> Float { Float((prim.held(key) as Double?) ?? absent) }
        let axis = ["X": 0, "Y": 1][(prim.held("axis") as USDToken?)?.string ?? "Z"] ?? 2
        func turned(_ bands: [Band]) -> Self { Self(turning: bands, about: axis, named: name) }
        switch kind {
        case "Cube":
            let half = number("size", 2) / 2
            let places = (0..<8).map { corner in
                func side(_ bit: Int) -> Float { corner & bit == 0 ? -half : half }
                return SIMD3(side(1), side(2), side(4))
            }
            return Self(name: name, positions: .single(places), counts: [Int32](repeating: 4, count: 6), corners: [0, 4, 6, 2, 1, 3, 7, 5, 0, 1, 5, 4, 2, 6, 7, 3, 0, 2, 3, 1, 4, 5, 7, 6])
        case "Plane":
            let half = SIMD2(number("width", 2), number("length", 2)) / 2
            let sides: [SIMD2<Float>] = [SIMD2(-half.x, -half.y), SIMD2(half.x, -half.y), half, SIMD2(-half.x, half.y)]
            let places = sides.map { side in
                let ways: [SIMD3<Float>] = [SIMD3(0, side.y, -side.x), SIMD3(side.x, 0, -side.y), SIMD3(side.x, side.y, 0)]
                return ways[axis]
            }
            return Self(name: name, positions: .single(places), counts: [4], corners: [0, 1, 2, 3])
        case "Sphere": return turned(Band.arc(radius: number("radius", 1), from: -.pi / 2, to: .pi / 2, steps: 24))
        case "Capsule":
            let (radius, half) = (number("radius", 0.5), number("height", 1) / 2)
            return turned(
                Band.arc(radius: radius, from: -.pi / 2, to: 0, about: -half) + [Band(SIMD2(radius, -half), SIMD2(radius, half))] + Band.arc(radius: radius, from: 0, to: .pi / 2, about: half))
        case _:
            let (radius, half) = (number("radius", 1), number("height", 2) / 2)
            let top: Float = kind == "Cone" ? 0 : radius
            let side = [Band(SIMD2(0, -half), SIMD2(radius, -half)), Band(SIMD2(radius, -half), SIMD2(top, half))]
            return turned(side + (top > 0 ? [Band(SIMD2(top, half), SIMD2(0, half))] : []))
        }
    }
}

extension USDValue.Matrix4d {
    fileprivate var simd: simd_double4x4 {
        simd_double4x4(
            (0..<4).map { index in
                let row = self[index]
                return SIMD4(row[0], row[1], row[2], row[3])
            })
    }
}

extension simd_quatd {
    fileprivate init(_ turn: USDValue.Quath) { self.init(ix: Double(turn.imaginary.x), iy: Double(turn.imaginary.y), iz: Double(turn.imaginary.z), r: Double(turn.real)) }

    fileprivate init(_ turn: USDValue.Quatf) { self.init(ix: Double(turn.imaginary.x), iy: Double(turn.imaginary.y), iz: Double(turn.imaginary.z), r: Double(turn.real)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ModelFile {
    func usd() async throws(RenderingError) -> ModelImport {
        let stage = try RenderingError.bridging(as: { _ in .unreadable(url, as: "a USD") }) { try USDStage.open(url) }
        var assembly = try ModelAssembly(self, up: stage.upAxis.string == "Z" ? SIMD3(0, 0, 1) : SIMD3(0, 1, 0), meters: stage.metersPerUnit)
        assembly.losses += (stage.hasAuthoredMetersPerUnit ? [] : [.unit(meters: stage.metersPerUnit)]) + missing(from: stage.rootLayer).map(ModelImport.Loss.file)
        var model = UsdModel(self)
        let places = try model.places(from: stage.pseudoRoot.children.map { prim in UsdVisit(prim: prim, group: assembly.root) }, in: &assembly)
        var lost: [ModelImport.Loss] = []
        let meshes = try await meshes(Array(places.map(\.source).uniqued()), in: &assembly) { source throws(RenderingError) in model.mesh(at: source, losses: &lost) }
        places.compactMap { place in meshes[place.source].map { mesh in (place: place, mesh: mesh) } }.forEach { place, mesh in
            assembly.place(mesh, named: place.name, in: place.group, at: place.transform, wearing: place.looks, isHidden: place.isHidden)
        }
        let clouds = model.points.map { prim, place in
            let placed = assembly.turn * place.transform
            let scale = Float(cbrt(abs(placed.determinant)))
            let points = prim.rows("points") { (row: USDValue.Vec3f) in simd_make_double3(placed * SIMD4(SIMD3<Double>(row.simd), 1)) }
            let (radii, colors) = (prim.rows("widths") { (row: Float) in row / 2 * scale }, prim.rows("primvars:displayColor") { (row: USDValue.Vec3f) in row.simd })
            return (rows: PointRows(places: points, radii: radii, colors: colors), place: place)
        }
        try await clouds.concurrentMap { rows, place async throws(RenderingError) in try await cloud(rows, named: place.name, in: place.group, isHidden: place.isHidden) }.forEach { cloud in
            assembly.place(cloud)
        }
        assembly.losses += lost
        return try await assembly.finished(SurfaceGraph.surfaces(in: stage, at: assembly.addresses), in: PictureFolder(of: url))
    }

    private func missing(from layer: USDLayer) -> [String] {
        var named: [String] = layer.subLayerPaths.map(\.authoredPath)
        layer.traverse(at: .absoluteRoot) { path in
            let prim = path.kind == .prim ? layer.prim(at: path) : nil
            named += (prim?.references ?? []).compactMap(\.assetPath) + (prim?.payloads ?? []).compactMap(\.assetPath)
        }
        let folder = url.deletingLastPathComponent()
        return url.pathExtension.lowercased() == "usdz"
            ? []
            : Array(named.uniqued()).filter { name in
                !name.isEmpty && !FileManager.default.fileExists(atPath: (name.hasPrefix("/") ? URL(filePath: name) : folder.appending(path: name)).path(percentEncoded: false))
            }
    }
}
