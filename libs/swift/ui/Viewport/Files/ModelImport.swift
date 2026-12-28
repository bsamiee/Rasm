internal import Algorithms
internal import Concurrency
internal import CryptoKit
public import Foundation
internal import IdentifiedCollections
public import Materials
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import OrderedCollections
public import Rendering
internal import Synchronization
public import UniformTypeIdentifiers
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ModelImport: Sendable {
    @MemberwiseInit(.public) public struct Assumptions: Equatable, Sendable {
        public var meters: Double = 1
        public var up: SIMD3<Double>? = nil
        public var vertical: SIMD3<Double> = SIMD3(0, 0, 1)
        public var pictureWidth: Float = 1
        public var mostOutlined: Int = 4_000_000
    }

    public enum Loss: Equatable, Sendable {
        case unit(meters: Double)
        case mesh(String, RenderingError)
        case shape(String, kind: String)
        case attribute(String, of: String)
        case material(String, RenderingError)
        case property(String, of: String)
        case animation(String)
        case camera(String)
        case light(String)
        case file(String)
        case feature(String)
    }

    private enum Format: String, CaseIterable {
        case usd
        case usda
        case usdc
        case usdz
        case gltf
        case glb
        case obj
        case ply
        case stl
    }

    public static let contentTypes: [UTType] = Format.allCases.compactMap { format in UTType(filenameExtension: format.rawValue) }.uniqued(on: \.identifier)

    public let scene: ModelScene
    public let root: ModelGroup.ID
    public let materials: [ModelMaterial.ID: MaterialImport]
    public let losses: [Loss]

    init(scene: ModelScene, root: ModelGroup.ID, materials: [ModelMaterial.ID: MaterialImport], losses: [Loss]) {
        (self.scene, self.root, self.materials, self.losses) = (scene, root, materials, losses)
    }

    // --- [READING]

    @concurrent public init(
        contentsOf url: URL, assuming assumed: Assumptions = Assumptions(), designs library: MaterialLibrary? = nil, on device: any MTLDevice, progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let lent = url.startAccessingSecurityScopedResource() ? url : nil
        defer { lent?.stopAccessingSecurityScopedResource() }
        let file = ModelFile(url: url, assumed: assumed, library: library, device: device, progress: progress)
        self =
            switch Format(rawValue: url.pathExtension.lowercased()) {
            case .usd, .usda, .usdc, .usdz: try await file.usd()
            case .gltf, .glb: try await file.gltf()
            case .obj: try await file.obj()
            case .ply: try await file.ply()
            case .stl: try await file.stl()
            case nil:
                throw .refused(
                    RenderingError.Refusal(.unsupported, stating: "\(url.lastPathComponent) is none of the models read here: \(Format.allCases.map(\.rawValue).formatted(.list(type: .and)))"))
            }
    }
}

struct ModelFile: Sendable {
    static let share = 0.8
    static let mostPlaced = 1 << 20
    private static let batch = 1 << 22

    let url: URL
    let assumed: ModelImport.Assumptions
    let library: MaterialLibrary?
    let device: any MTLDevice
    let progress: (@Sendable (Double) async -> Void)?

    var name: String { url.lastPathComponent }

    var title: String { url.deletingPathExtension().lastPathComponent }

    func refusal(_ reason: RenderingError.Refusal.Reason = .malformed, at place: String? = nil, _ statement: String) -> RenderingError {
        .refused(RenderingError.Refusal(reason, at: place, stating: "\(name) \(statement)"))
    }

    func contents() throws(RenderingError) -> Data {
        let data = try RenderingError.bridging(as: { _ in .unreadable(url, as: "a model") }) { try Data(contentsOf: url, options: .mappedIfSafe) }
        return switch data.isEmpty {
        case true: throw refusal("is empty")
        case false: data
        }
    }

    // --- [MESHES]

    func meshes<Key: Hashable & Sendable>(
        _ keys: [Key], in assembly: inout ModelAssembly, from start: Double = 0, reading read: (Key) throws(RenderingError) -> PolygonMesh?
    ) async throws(RenderingError) -> [Key: SurfaceMesh] {
        var (made, known, waiting): ([Key: SurfaceMesh], [Data: SurfaceMesh], ArraySlice<Key>) = ([:], [:], keys[...])
        while let batch = try waiting.isEmpty ? nil : batch(from: &waiting, reading: read) {
            try RenderingError.checkCancellation()
            let fitted = await batch.concurrentMap { row in
                (key: row.key, name: row.mesh.name, outcome: Result { () throws(RenderingError) in try row.mesh.fitted() }.map { fitted in (fitted.mesh, fitted.lost, Data(fitted.mesh.digest)) })
            }
            let rows = fitted.compactMap { row -> (key: Key, mesh: PolygonMesh, digest: Data)? in
                switch row.outcome {
                case .success(let (mesh, lost, digest)):
                    assembly.losses += lost.map { attribute in .attribute(attribute, of: row.name) }
                    return (row.key, mesh, digest)
                case .failure(let error):
                    assembly.losses.append(.mesh(row.name, error))
                    return nil
                }
            }
            let fresh = Array(rows.uniqued(on: \.digest).filter { row in known[row.digest] == nil })
            let surfaces = await fresh.concurrentMap { [device, assumed] row in
                (row.digest, row.mesh.name, await Result { () async throws(RenderingError) in try await row.mesh.surface(isOutlined: row.mesh.corners.count / 3 < assumed.mostOutlined, on: device) })
            }
            _ = try surfaces.map { digest, name, outcome throws(RenderingError) in
                switch outcome {
                case .success(let surface): known[digest] = surface
                case .failure(.unmet(.parameters)), .failure(.unmet(.requiredInput)): assembly.losses.append(.mesh(name, refusal(.absent, at: name, "holds no surface in \(name)")))
                case .failure(let error): throw error
                }
            }
            made.merge(rows.compactMap { row in known[row.digest].map { surface in (row.key, surface) } }) { _, latest in latest }
            await progress?(start + (Self.share - start) * Double(keys.count - waiting.count) / Double(keys.count))
        }
        return made
    }

    private func batch<Key>(
        from waiting: inout ArraySlice<Key>, room: Int = ModelFile.batch, reading read: (Key) throws(RenderingError) -> PolygonMesh?
    ) throws(RenderingError) -> [(key: Key, mesh: PolygonMesh)] {
        switch (room > 0, waiting.first) {
        case (true, let key?):
            waiting.removeFirst()
            let mesh = try read(key)
            return (mesh.map { mesh in [(key: key, mesh: mesh)] } ?? []) + (try batch(from: &waiting, room: room - max(mesh?.size ?? 0, Self.batch / 256), reading: read))
        case (_, _): return []
        }
    }
}

// --- [ASSEMBLY] ------------------------------------------------------------------------

struct ModelAssembly: Sendable {
    enum Look: Hashable, Sendable {
        case material(String)
        case color(SIMD4<Float>)
        case plain
    }

    private static let made = Atomic<Int>(1 << 32)

    let file: ModelFile
    let turn: simd_double4x4
    let root: ModelGroup.ID
    var losses: [ModelImport.Loss] = []
    private var groups: IdentifiedArrayOf<ModelGroup> = []
    private var objects: [ModelObject] = []
    private var clouds: [ModelCloud] = []
    private var worn: OrderedDictionary<Look, ModelMaterial.ID> = [:]

    init(_ file: ModelFile, up: SIMD3<Double>, meters: Double?) throws(RenderingError) {
        let (from, to) = (simd_normalize(up), simd_normalize(file.assumed.vertical))
        let scale = meters ?? file.assumed.meters
        try RenderingError.require(scale > 0 && scale.isFinite && (from + to).sum().isFinite, .parameters)
        let side = simd_normalize(simd_cross(from, abs(from.x) < 0.9 ? SIMD3(1, 0, 0) : SIMD3(0, 1, 0)))
        let turned = simd_dot(from, to) > -1 + 1e-12 ? simd_quatd(from: from, to: to) : simd_quatd(angle: .pi, axis: side)
        (self.file, turn, root) = (file, simd_double4x4(turned) * simd_double4x4(diagonal: SIMD4(scale, scale, scale, 1)), Self.next())
        groups = [ModelGroup(id: root, name: file.title)]
        losses = meters == nil ? [.unit(meters: scale)] : []
    }

    private static func next() -> Int { made.wrappingAdd(1, ordering: .relaxed).oldValue }

    // --- [PARTS]

    mutating func group(_ name: String, in parent: ModelGroup.ID) -> ModelGroup.ID {
        let group = ModelGroup(id: Self.next(), name: name, parent: parent)
        groups.append(group)
        return group.id
    }

    mutating func place(_ mesh: SurfaceMesh, named name: String, in group: ModelGroup.ID, at transform: simd_double4x4 = matrix_identity_double4x4, wearing looks: [Look], isHidden: Bool = false) {
        let placed = turn * transform
        let isPlaced = [placed.columns.0, placed.columns.1, placed.columns.2, placed.columns.3].allSatisfy { column in column.sum().isFinite }
        let materials = looks.allSatisfy { look in look == .plain } ? [] : looks.map { look in material(look) }
        objects += isPlaced ? [ModelObject(id: Self.next(), name: name, group: group, mesh: mesh, transform: placed, materials: materials, isHidden: isHidden)] : []
        losses += isPlaced ? [] : [.mesh(name, file.refusal(at: name, "places \(name) at no number"))]
    }

    mutating func place(_ cloud: ModelCloud) { clouds.append(cloud) }

    private mutating func material(_ look: Look) -> ModelMaterial.ID {
        let id = worn[look] ?? Self.next()
        worn[look] = id
        return id
    }

    var addresses: Set<String> {
        Set(
            worn.keys.compactMap { look in
                switch look {
                case .material(let address): address
                case .color, .plain: nil
                }
            })
    }

    // --- [RESULT]

    func finished(_ graphs: [SurfaceGraph] = [], in pictures: PictureFolder? = nil) async throws(RenderingError) -> ModelImport {
        switch objects.isEmpty && clouds.isEmpty {
        case true: throw losses.firstNonNil(\.meshRefusal) ?? file.refusal(.absent, "holds no surface, line or cloud")
        case false: ()
        }
        try RenderingError.checkCancellation()
        let stated = Dictionary(graphs.map { graph in (graph.address, graph) }) { first, _ in first }
        let used = graphs.filter { graph in worn[.material(graph.address)] != nil }
        let read =
            switch (used.isEmpty ? nil : file.library, pictures) {
            case (let library?, let pictures?): await library.materials(of: used, in: pictures, spanning: file.assumed.pictureWidth, unpackingTo: nil)
            case (nil, _), (_, nil): [MaterialImport]()
            }
        let opened = Dictionary(read.map { material in (material.address, material) }) { first, _ in first }
        let dressed = await worn.elements.concurrentMap(maxConcurrent: 4) { look, id in await dressed(look, as: id, opened: opened, stated: stated) }
        try RenderingError.checkCancellation()
        await file.progress?(1)
        let held = Set((objects.map(\.group) + clouds.map(\.group)).compactMap(\.self).uniqued().flatMap { group in ancestry(of: group) })
        let scene = ModelScene(objects, materials: dressed.map(\.material), groups: groups.elements.filter { group in held.contains(group.id) || group.id == root }, clouds: clouds)
        let materials = dressed.compactMap { row in row.opened.map { opened in (row.material.id, opened) } }
        return ModelImport(scene: scene, root: root, materials: Dictionary(uniqueKeysWithValues: materials), losses: losses + dressed.flatMap(\.losses))
    }

    private func ancestry(of group: ModelGroup.ID) -> [ModelGroup.ID] { Array(sequence(first: group) { id in groups[id: id]?.parent }) }

    private func dressed(
        _ look: Look, as id: ModelMaterial.ID, opened: [String: MaterialImport], stated: [String: SurfaceGraph]
    ) async -> (material: ModelMaterial, opened: MaterialImport?, losses: [ModelImport.Loss]) {
        let plain = SIMD4<Float>(0.8, 0.8, 0.8, 1)
        switch look {
        case .plain: return (ModelMaterial(id: id, color: plain), nil, [])
        case .color(let color): return (ModelMaterial(id: id, color: color), nil, [])
        case .material(let address):
            switch (opened[address], stated[address]) {
            case (let material?, _):
                let surface = await Result { () async throws(RenderingError) in try await material.modelSurface() }
                let lost = material.unread.map { property in ModelImport.Loss.property(property, of: material.name) }
                switch surface {
                case .success(let surface): return (ModelMaterial(id: id, name: material.name, color: material.color ?? plain, surface: surface), material, lost)
                case .failure(let error): return (ModelMaterial(id: id, name: material.name, color: material.color ?? plain), material, lost + [.material(material.name, error)])
                }
            case (nil, let graph?): return (ModelMaterial(id: id, name: graph.name, color: graph.color ?? plain), nil, graph.color == nil ? [.material(graph.name, .unavailable(.materials))] : [])
            case (nil, nil):
                return (ModelMaterial(id: id, name: address, color: plain), nil, [.material(address, file.refusal(.missing, at: address, "names the material \(address) and does not hold it"))])
            }
        }
    }
}

extension ModelImport.Loss {
    fileprivate var meshRefusal: RenderingError? {
        switch self {
        case .mesh(_, let error): error
        case .unit, .shape, .attribute, .material, .property, .animation, .camera, .light, .file, .feature: nil
        }
    }
}

extension MaterialImport {
    fileprivate func modelSurface() async throws(RenderingError) -> MaterialSurface {
        switch surface {
        case .maps(let maps): .baked(maps)
        case .design(let design): .program(try await MaterialProgram(design), extent: extent)
        case .refused(let error): throw error
        }
    }
}
