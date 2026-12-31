internal import MemberwiseInit
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
public import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportPlane: Equatable, Sendable {
    public static let ground = Self(at: .zero, across: SIMD3(1, 0, 0), up: SIMD3(0, 1, 0))
    public static let upright = Self(at: .zero, across: SIMD3(1, 0, 0), up: SIMD3(0, 0, 1))

    public let origin: SIMD3<Double>
    public let across: SIMD3<Double>
    public let up: SIMD3<Double>

    private init(at origin: SIMD3<Double>, across: SIMD3<Double>, up: SIMD3<Double>) { (self.origin, self.across, self.up) = (origin, across, up) }

    public init?(origin: SIMD3<Double>, normal: SIMD3<Double>, across axis: SIMD3<Double>) {
        func unit(_ way: SIMD3<Double>) -> SIMD3<Double> { simd_normalize(way / simd_reduce_max(simd_abs(way))) }
        let facing = unit(normal)
        let up = unit(simd_cross(facing, unit(axis)))
        switch up {
        case let up where origin.isFinite && up.isFinite: self.init(at: origin, across: simd_cross(up, facing), up: up)
        default: return nil
        }
    }

    public var normal: SIMD3<Double> { simd_cross(across, up) }

    var sheet: viewport_sheet { viewport_sheet(origin: (origin.x, origin.y, origin.z), across: (across.x, across.y, across.z), up: (up.x, up.y, up.z)) }

    public func record(from place: SIMD3<Double>) throws(RenderingError) -> viewport_plane {
        let start = SIMD3<Float>(origin - place)
        try RenderingError.require(start.isFinite, .parameters)
        return viewport_plane(origin: packed_float3(start), across: packed_float3(SIMD3<Float>(across)), up: packed_float3(SIMD3<Float>(up)))
    }
}

@MemberwiseInit(.public) public struct ViewportSection: Equatable, Sendable {
    @Init(label: "_") public var planes: [ViewportPlane] = []
    public var isNotched: Bool = false
    public var tolerance: Float = 0.000_1

    func record(seen view: shading_camera_view, from origin: SIMD3<Double>) throws(RenderingError) -> viewport_section {
        let limit = Int(viewport_section_most_planes)
        try RenderingError.require(planes.count <= limit, .capacity(planes.count, limit: limit))
        try RenderingError.require(tolerance.isFinite, .parameters)
        var cut = viewport_cut()
        (cut.count, cut.notched) = (UInt32(planes.count), isNotched ? 1 : 0)
        let records = try planes.map { plane throws(RenderingError) in try plane.record(from: origin) }
        withUnsafeMutableBytes(of: &cut.planes) { target in records.withUnsafeBytes { bytes in unsafe target.copyMemory(from: bytes) } }
        return viewport_section(camera: view, cut: cut, tolerance: max(0, tolerance))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension packed_float3 {
    func unit() throws(RenderingError) -> Self {
        let way = SIMD3<Float>(self)
        let unit = simd_normalize(way / simd_reduce_max(simd_abs(way)))
        try RenderingError.require(unit.isFinite, .parameters)
        return Self(unit)
    }
}
