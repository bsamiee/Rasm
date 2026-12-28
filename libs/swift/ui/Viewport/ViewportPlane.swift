internal import MemberwiseInit
internal import ParametersLayout
internal import Rendering
internal import ShadingLayout
internal import ViewportLayout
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
        let facing = simd_normalize(normal)
        let up = simd_cross(facing, axis)
        switch simd_length_squared(up) {
        case Double.leastNormalMagnitude...Double.greatestFiniteMagnitude where origin.sum().isFinite:
            self.init(at: origin, across: simd_normalize(simd_cross(up, facing)), up: simd_normalize(up))
        default: return nil
        }
    }

    public var normal: SIMD3<Double> { simd_cross(across, up) }

    var sheet: viewport_sheet { viewport_sheet(origin: (origin.x, origin.y, origin.z), across: (across.x, across.y, across.z), up: (up.x, up.y, up.z)) }

    func record(from place: SIMD3<Double>) -> viewport_plane {
        viewport_plane(origin: packed_float3(SIMD3<Float>(origin - place)), across: packed_float3(SIMD3<Float>(across)), up: packed_float3(SIMD3<Float>(up)))
    }
}

@MemberwiseInit(.public) public struct ViewportSection: Equatable, Sendable {
    @Init(label: "_") public var planes: [ViewportPlane] = []
    public var isNotched: Bool = false
    public var tolerance: Float = 0.000_1
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ViewportSection {
    func record(seen view: shading_camera_view, from origin: SIMD3<Double>) throws(RenderingError) -> viewport_section {
        let limit = Int(viewport_section_most_planes)
        try RenderingError.require(planes.count <= limit, .capacity(planes.count, limit: limit))
        let held = planes.map { plane in plane.record(from: origin) } + repeatElement(viewport_plane(), count: limit - planes.count)
        let cut = viewport_cut(planes: (held[0], held[1], held[2], held[3], held[4], held[5], held[6], held[7]), count: UInt32(planes.count), notched: isNotched ? 1 : 0)
        return viewport_section(camera: view, cut: cut, tolerance: max(0, tolerance))
    }
}

extension packed_float3 {
    var vector: SIMD3<Float> { SIMD3(x, y, z) }

    func unit() throws(RenderingError) -> Self {
        let unit = simd_normalize(vector / simd_reduce_max(simd_abs(vector)))
        try RenderingError.require(unit.sum().isFinite, .parameters)
        return Self(unit)
    }
}
