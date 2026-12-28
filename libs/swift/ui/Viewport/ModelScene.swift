public import IdentifiedCollections
public import Materials
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import Synchronization
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ModelMaterial: Identifiable, Equatable, Sendable {
    private static let made = Atomic<UInt64>(0)

    public let id: Int
    public var color: SIMD4<Float>
    public var surface: MaterialSurface? { didSet { revision = Self.revision(of: surface) } }
    private var revision: UInt64

    public init(id: Int, color: SIMD4<Float> = .one, surface: MaterialSurface? = nil) { (self.id, self.color, self.surface, revision) = (id, color, surface, Self.revision(of: surface)) }

    private static func revision(of surface: MaterialSurface?) -> UInt64 { surface == nil ? 0 : made.wrappingAdd(1, ordering: .relaxed).newValue }

    public static func == (lhs: Self, rhs: Self) -> Bool { (lhs.id, lhs.color, lhs.revision) == (rhs.id, rhs.color, rhs.revision) }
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
    public var clouds: [ModelCloud] = []
    public var charts: [ModelChart] = []

    public init(_ objects: [ModelObject], materials: [ModelMaterial] = [], clouds: [ModelCloud] = [], charts: [ModelChart] = []) {
        self.init(IdentifiedArray(objects, uniquingIDsWith: { _, later in later }), materials: IdentifiedArray(materials, uniquingIDsWith: { _, later in later }), clouds: clouds, charts: charts)
    }

    var isColored: Bool { objects.contains { object in object.mesh.hasColors } }

    public var bounds: BoundingBox { objects.lazy.filter { object in !object.isHidden }.reduce(.empty) { held, object in held.union(object.bounds) } }

    var device: (any MTLDevice)? { objects.first?.mesh.storage.device ?? clouds.first?.cloud.splats.device }

    func number(of material: ModelMaterial.ID) -> UInt32? { materials.index(id: material).map { index in UInt32(index) } }
}
