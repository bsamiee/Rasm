public import IdentifiedCollections
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ModelMaterial: Identifiable, Equatable, Sendable {
    public let id: Int
    public var color: SIMD4<Float> = .one
}

public enum SectionFill: Equatable, Sendable {
    case enclosed
    case below
    case empty
}

@MemberwiseInit(.public) public struct ModelObject: Identifiable, Equatable, Sendable {
    public let id: Int
    public var mesh: SurfaceMesh
    public var transform: simd_double4x4 = matrix_identity_double4x4
    public var materials: [ModelMaterial.ID] = []
    public var cutMaterial: ModelMaterial.ID? = nil
    public var fill: SectionFill = .enclosed
    public var precedence: Int = 0
    public var isHidden: Bool = false

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.transform == rhs.transform && lhs.differsOnlyInPlace(from: rhs) }

    public var bounds: BoundingBox { mesh.bounds.transformed(by: transform) }

    public func material(at slot: Int) -> ModelMaterial.ID? { materials.isEmpty ? nil : materials[min(max(0, slot), materials.count - 1)] }

    func material(cutting part: SurfaceMesh.Part) -> ModelMaterial.ID? { cutMaterial ?? material(at: part.slot) }

    func differsOnlyInPlace(from other: Self) -> Bool {
        id == other.id && mesh.storage === other.mesh.storage && materials == other.materials && cutMaterial == other.cutMaterial && fill == other.fill && precedence == other.precedence
            && isHidden == other.isHidden
    }
}

@MemberwiseInit(.public) public struct ModelScene: Equatable, Sendable {
    @Init(label: "_") public var objects: IdentifiedArrayOf<ModelObject> = []
    public var materials: IdentifiedArrayOf<ModelMaterial> = []

    public init(_ objects: [ModelObject], materials: [ModelMaterial] = []) {
        self.init(IdentifiedArray(objects, uniquingIDsWith: { _, later in later }), materials: IdentifiedArray(materials, uniquingIDsWith: { _, later in later }))
    }

    var isColored: Bool { objects.contains { object in object.mesh.hasColors } }

    public var bounds: BoundingBox { objects.lazy.filter { object in !object.isHidden }.reduce(.empty) { held, object in held.union(object.bounds) } }

    var device: (any MTLDevice)? { objects.first?.mesh.storage.device }

    func number(of material: ModelMaterial.ID) -> UInt32? { materials.index(id: material).map { index in UInt32(index) } }
}
