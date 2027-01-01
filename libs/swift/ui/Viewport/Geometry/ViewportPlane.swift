internal import MemberwiseInit
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
public import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportPlane: Hashable, Sendable {
    public static let ground = Self(at: .zero, across: SIMD3(1, 0, 0), up: SIMD3(0, 1, 0))
    public static let upright = Self(at: .zero, across: SIMD3(1, 0, 0), up: SIMD3(0, 0, 1))

    public let origin: SIMD3<Double>
    public let across: SIMD3<Double>
    public let up: SIMD3<Double>

    public init?(origin: SIMD3<Double>, normal: SIMD3<Double>, across axis: SIMD3<Double>) {
        func unit(_ way: SIMD3<Double>) -> SIMD3<Double> { simd_normalize(way / simd_norm_inf(way)) }
        let (facing, right) = (unit(normal), unit(axis))
        switch simd_cross(facing, right) {
        case let tangent where origin.isFinite && tangent.isFinite && tangent != .zero && right != facing && right != -facing:
            let up = unit(tangent)
            self.init(at: origin, across: simd_cross(up, facing), up: up)
        default: return nil
        }
    }

    private init(at origin: SIMD3<Double>, across: SIMD3<Double>, up: SIMD3<Double>) { (self.origin, self.across, self.up) = (origin, across, up) }

    public var normal: SIMD3<Double> { simd_cross(across, up) }

    public func signedDistance(to point: SIMD3<Double>) -> Double { simd_dot(normal, point - origin) }

    public func coordinates(of point: SIMD3<Double>) -> SIMD2<Double> {
        let offset = point - origin
        return SIMD2(simd_dot(offset, across), simd_dot(offset, up))
    }

    public func point(at coordinates: SIMD2<Double>, height: Double = 0) -> SIMD3<Double> { origin.addingProduct(across, coordinates.x).addingProduct(up, coordinates.y).addingProduct(normal, height) }

    public func intersection(with ray: (origin: SIMD3<Double>, direction: SIMD3<Double>)) -> (point: SIMD3<Double>, parameter: Double)? {
        let scale = simd_norm_inf(ray.direction)
        let direction = ray.direction / scale
        let rate = simd_dot(normal, direction)
        let crosses = abs(rate) > Double.ulpOfOne * simd_length(direction)
        let travel = -signedDistance(to: ray.origin) / rate
        let parameter = travel / scale
        let point = ray.origin.addingProduct(direction, travel)
        return crosses && travel >= 0 && point.isFinite && parameter.isFinite ? (point, parameter) : nil
    }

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

    public func contains(_ point: SIMD3<Double>) -> Bool {
        let limit = -Double(max(0, tolerance))
        func kept(_ plane: ViewportPlane) -> Bool { plane.signedDistance(to: point) <= limit }
        return point.isFinite && tolerance.isFinite && (isNotched && !planes.isEmpty ? planes.contains(where: kept) : planes.allSatisfy(kept))
    }

    func record(seen view: shading_camera_view, from origin: SIMD3<Double>) throws(RenderingError) -> viewport_section {
        let limit = Int(viewport_section_most_planes)
        try RenderingError.require(planes.count <= limit, .capacity(planes.count, limit: limit))
        try RenderingError.require(tolerance.isFinite, .parameters)
        var cut = viewport_cut()
        cut.notched = isNotched ? 1 : 0
        let records = try planes.map { plane throws(RenderingError) in try plane.record(from: origin) }
        cut.count = try unsafe RecordLayout.copying(records.span, into: &cut.planes)
        return viewport_section(camera: view, cut: cut, tolerance: max(0, tolerance))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension packed_float3 {
    func unit(allowingZero: Bool = false) throws(RenderingError) -> Self {
        let way = SIMD3<Float>(self)
        let unit = allowingZero && way == .zero ? way : simd_normalize(way / simd_norm_inf(way))
        try RenderingError.require(unit.isFinite, .parameters)
        return Self(unit)
    }
}
