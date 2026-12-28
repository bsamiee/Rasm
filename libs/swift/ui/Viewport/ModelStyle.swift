public import Effects
internal import MemberwiseInit
public import Rendering
public import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ModelPlane: Equatable, Sendable {
    public let origin: SIMD3<Double>
    public let normal: SIMD3<Double>
    public let across: SIMD3<Double>

    public init?(origin: SIMD3<Double>, normal: SIMD3<Double>, across: SIMD3<Double>? = nil) {
        let facing = simd_normalize(normal)
        let level: SIMD3<Double> = simd_cross(SIMD3(0, 0, 1), facing)
        let ways: [SIMD3<Double>?] = [across, level, SIMD3(1, 0, 0)]
        let up = ways.lazy.compactMap(\.self).map { axis -> SIMD3<Double> in simd_cross(facing, axis) }.first { axis in simd_length(axis) > 1e-3 }
        switch up.map(simd_normalize) {
        case let up? where origin.x.isFinite && origin.y.isFinite && origin.z.isFinite: (self.origin, self.normal, self.across) = (origin, facing, simd_cross(up, facing))
        case nil, .some: return nil
        }
    }

    public var up: SIMD3<Double> { simd_cross(normal, across) }

    var sheet: viewport_sheet { viewport_sheet(origin: (origin.x, origin.y, origin.z), across: (across.x, across.y, across.z), up: (up.x, up.y, up.z)) }

    func record(from place: SIMD3<Double>) -> viewport_plane {
        viewport_plane(origin: packed_float3(SIMD3<Float>(origin - place)), across: packed_float3(SIMD3<Float>(across)), up: packed_float3(SIMD3<Float>(up)))
    }
}

public enum SectionRemoval: Equatable, Sendable {
    case beyondAnyPlane
    case beyondEveryPlane
}

@MemberwiseInit(.public) public struct ModelSection: Equatable, Sendable {
    @Init(label: "_") public var planes: [ModelPlane] = []
    public var removal: SectionRemoval = .beyondAnyPlane
    public var tolerance: Float = 0.000_1
}

@MemberwiseInit(.public) public struct ModelStyle: Equatable, Sendable {
    public var surface: SurfaceAppearance = .headlit()
    public var isFaceted: Bool = false
    public var textures: [SurfaceTexture] = []
    public var occlusion: viewport_occlusion? = nil
    public var shadow: SurfaceShadow? = nil
    public var reflection: SurfaceReflection? = nil
    public var relief: viewport_relief? = nil
    public var marks: [SurfaceMarks] = []
    public var section: ModelSection = ModelSection()
    public var lines: ModelLines? = nil
    public var layers: [SurfaceLayers] = []
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ModelStyle: Ranged {
    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let parts: [[RenderingError.Refusal]] = [
            occlusion.refusals, (shadow?.record).refusals, (reflection?.record).refusals, relief.refusals, textures.flatMap(\.refusals), marks.flatMap(\.refusals), lines?.refusals ?? [],
            layers.flatMap(\.refusals)
        ]
        return parts.flatMap(\.self)
    }
}

extension ModelSection {
    func cut(from origin: SIMD3<Double>) throws(RenderingError) -> viewport_cut {
        let limit = Int(viewport_section_most_planes)
        try RenderingError.require(planes.count <= limit, .capacity(planes.count, limit: limit))
        let held = planes.map { plane in plane.record(from: origin) } + repeatElement(viewport_plane(), count: limit - planes.count)
        return viewport_cut(planes: (held[0], held[1], held[2], held[3], held[4], held[5], held[6], held[7]), count: UInt32(planes.count), notched: removal == .beyondEveryPlane ? 1 : 0)
    }

    func record(in camera: Camera, width: Int, height: Int) throws(RenderingError) -> viewport_section {
        viewport_section(camera: try camera.view(width: width, height: height), cut: try cut(from: camera.origin), tolerance: max(0, tolerance))
    }
}
