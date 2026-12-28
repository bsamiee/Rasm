internal import MemberwiseInit
internal import Rendering
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum SectionFill: Equatable, Sendable {
    case enclosed
    case below
    case empty
}

@MemberwiseInit(.public) public struct ModelObject: Identifiable, Sendable {
    public let id: Int
    public var mesh: SurfaceMesh
    public var transform: simd_double4x4 = matrix_identity_double4x4
    public var colors: [SIMD4<Float>] = [.one]
    public var cutSlot: Int? = nil
    public var fill: SectionFill = .enclosed
    public var precedence: Int = 0
    public var isHidden: Bool = false

    var bounds: BoundingBox { mesh.bounds.transformed(by: transform) }

    var slotColors: [SIMD4<Float>] { (0..<mesh.slotCount).map { slot in colors.isEmpty ? .one : colors[min(slot, colors.count - 1)] } }
}

@MemberwiseInit(.public) public struct ModelScene: Sendable { @Init(label: "_") public var objects: [ModelObject] = [] }
