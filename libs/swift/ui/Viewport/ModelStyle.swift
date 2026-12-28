internal import MemberwiseInit
internal import Rendering
internal import ShadingLayout
internal import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ModelPlane: Equatable, Sendable {
    public let origin: SIMD3<Double>
    public let normal: SIMD3<Double>
    public let across: SIMD3<Double>

    public init?(origin: SIMD3<Double>, normal: SIMD3<Double>, across: SIMD3<Double>? = nil) {
        let facing = simd_normalize(normal)
        let up = [across, simd_cross(SIMD3(0, 0, 1), facing), SIMD3(1, 0, 0)].lazy.compactMap(\.self).map { axis in simd_cross(facing, axis) }.first { axis in simd_length(axis) > 1e-3 }
        switch up.map(simd_normalize) {
        case let up? where origin.x.isFinite && origin.y.isFinite && origin.z.isFinite: (self.origin, self.normal, self.across) = (origin, facing, simd_cross(up, facing))
        case nil, .some: return nil
        }
    }

    public var up: SIMD3<Double> { simd_cross(normal, across) }

    func record(in camera: Camera) -> viewport_plane { viewport_plane(origin: packed_float3(camera.scene(origin)), across: packed_float3(SIMD3<Float>(across)), up: packed_float3(SIMD3<Float>(up))) }
}

public enum SurfaceAppearance: Equatable, Sendable {
    case plain
    case headlit(shade: Float = 0.35)

    var table: viewport_tone_table {
        let range: SIMD2<Float> =
            switch self {
            case .plain: SIMD2(-2, -1)
            case .headlit(let shade): SIMD2(-shade / max(1 - shade, .ulpOfOne), 1)
            }
        return viewport_tone_table(
            camera: .init(), across: .init(tone: .facing, range: range), down: .init(tone: .depth, range: SIMD2(0, .infinity)), light: packed_float3(x: 0, y: 0, z: 1), turn: 0, material: 1,
            highlight: 0, shininess: 1, colors: 0)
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
    public var section: ModelSection = ModelSection()
    public var layers: [SurfaceLayers] = []
}
