public import IdentifiedCollections
public import Materials
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ModelMaterial: Identifiable, Equatable, Sendable {
    public let id: Int
    public var name: String = ""
    public var color: SIMD4<Float> = .one
    public var surface: MaterialSurface? = nil
}

public enum SectionFill: Equatable, Sendable {
    case enclosed
    case below
    case empty
}

@MemberwiseInit(.public) public struct ModelGroup: Identifiable, Equatable, Sendable {
    public let id: Int
    public var name: String
    public var parent: ModelGroup.ID? = nil
}

@MemberwiseInit(.public) public struct ModelObject: Identifiable, Equatable, Sendable {
    public let id: Int
    public var name: String = ""
    public var group: ModelGroup.ID? = nil
    public var mesh: SurfaceMesh
    public var transform: simd_double4x4 = matrix_identity_double4x4
    public var materials: [ModelMaterial.ID] = []
    public var cutMaterial: ModelMaterial.ID? = nil
    public var fill: SectionFill = .enclosed
    public var precedence: Int = 0
    public var isHidden: Bool = false

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.transform == rhs.transform && lhs.name == rhs.name && lhs.group == rhs.group && lhs.isDrawnAlike(rhs) }

    public var bounds: BoundingBox { mesh.bounds.transformed(by: transform) }

    public func material(at slot: Int) -> ModelMaterial.ID? { materials.isEmpty ? nil : materials[min(max(0, slot), materials.count - 1)] }

    func material(cutting part: SurfaceMesh.Part) -> ModelMaterial.ID? { cutMaterial ?? material(at: part.slot) }

    func isDrawnAlike(_ other: Self) -> Bool {
        id == other.id && mesh.storage.buffer === other.mesh.storage.buffer && materials == other.materials && cutMaterial == other.cutMaterial && fill == other.fill && precedence == other.precedence
            && isHidden == other.isHidden
    }
}

@MemberwiseInit(.public) public struct ModelScene: Equatable, Sendable {
    @Init(label: "_") public var objects: IdentifiedArrayOf<ModelObject> = []
    public var materials: IdentifiedArrayOf<ModelMaterial> = []
    public var groups: IdentifiedArrayOf<ModelGroup> = []
    public var clouds: [ModelCloud] = []
    public var charts: [ModelChart] = []

    public init(_ objects: [ModelObject], materials: [ModelMaterial] = [], groups: [ModelGroup] = [], clouds: [ModelCloud] = [], charts: [ModelChart] = []) {
        self.init(
            IdentifiedArray(objects, uniquingIDsWith: { _, later in later }), materials: IdentifiedArray(materials, uniquingIDsWith: { _, later in later }),
            groups: IdentifiedArray(groups, uniquingIDsWith: { _, later in later }), clouds: clouds, charts: charts)
    }

    var isColored: Bool { objects.contains { object in object.mesh.hasColors } }

    public var bounds: BoundingBox {
        let shown = clouds.lazy.filter { cloud in !cloud.isHidden }.reduce(BoundingBox.empty) { held, cloud in held.union(cloud.box ?? cloud.cloud.bounds ?? .empty) }
        return objects.lazy.filter { object in !object.isHidden }.reduce(shown) { held, object in held.union(object.bounds) }
    }

    var device: (any MTLDevice)? { objects.first?.mesh.storage.buffer.device ?? clouds.first?.cloud.splats.device }

    func number(of material: ModelMaterial.ID) -> UInt32? { materials.index(id: material).map { index in UInt32(index) } }

    // --- [GROUPS]

    public mutating func add(_ other: Self) {
        other.objects.forEach { object in objects.updateOrAppend(object) }
        other.materials.forEach { material in materials.updateOrAppend(material) }
        other.groups.forEach { group in groups.updateOrAppend(group) }
        (clouds, charts) = (clouds + other.clouds, charts + other.charts)
    }

    public func groups(above group: ModelGroup.ID?) -> [ModelGroup] {
        let first = group.flatMap { id in groups[id: id] }
        return first.map { first in Array(sequence(first: first) { group in group.parent.flatMap { id in groups[id: id] } }.prefix(groups.count)) } ?? []
    }

    public func objects(in group: ModelGroup.ID) -> Set<ModelObject.ID> {
        let below = Dictionary(grouping: groups.elements, by: \.parent)
        let levels = sequence(first: Set([group])) { level in
            let next = Set(level.flatMap { id in below[id] ?? [] }.map(\.id))
            return next.isEmpty ? nil : next
        }
        let held = levels.prefix(groups.count + 1).reduce(Set<ModelGroup.ID>()) { held, level in held.union(level) }
        return Set(objects.elements.filter { object in object.group.map(held.contains) ?? false }.map(\.id))
    }
}
