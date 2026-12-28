internal import Effects
public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct SplatCloud: Sendable {
    public enum Degree: UInt32, Sendable {
        case constant
        case linear
        case quadratic
        case cubic

        public var coefficients: Int { Int((rawValue + 1) * (rawValue + 1)) }
    }

    public struct Splat: BitwiseCopyable, Sendable {
        private let record: effect_splat

        fileprivate var middle: SIMD3<Float> { SIMD3(record.center.x, record.center.y, record.center.z) }

        public init(center: SIMD3<Float>, opacity: Float, axes: simd_float3x3) {
            let (first, second, third) = axes.columns
            record = effect_splat(center: packed_float3(center), opacity: min(max(0, opacity), 1), axes: (packed_float3(first), packed_float3(second), packed_float3(third)))
        }
    }

    public struct Harmonic: BitwiseCopyable, Sendable {
        private let red: Float16
        private let green: Float16
        private let blue: Float16

        public init(_ color: SIMD3<Float>) { (red, green, blue) = (Float16(color.x), Float16(color.y), Float16(color.z)) }
    }

    public let splats: any MTLBuffer
    public let harmonics: any MTLBuffer
    public let count: Int
    public let degree: Degree
    public let origin: SIMD3<Double>
    public let bounds: BoundingBox?

    public init(splats: any MTLBuffer, harmonics: any MTLBuffer, count: Int, degree: Degree, from origin: SIMD3<Double> = .zero, within bounds: BoundingBox? = nil) throws(RenderingError) {
        let isHeld = count > 0 && splats.length / MemoryLayout<Splat>.stride >= count && harmonics.length / (MemoryLayout<Harmonic>.stride * degree.coefficients) >= count
        try RenderingError.require(isHeld, .parameters)
        try RenderingError.require(splats.device === harmonics.device, .sameDevice)
        (self.splats, self.harmonics, self.count, self.degree, self.origin, self.bounds) = (splats, harmonics, count, degree, origin, bounds)
    }

    public init(_ splats: [Splat], harmonics: [Harmonic], degree: Degree, from origin: SIMD3<Double> = .zero, on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require(!splats.isEmpty && harmonics.count == splats.count * degree.coefficients, .parameters)
        try self.init(
            splats: device.buffer(copying: splats.span, label: "Viewport.Splats"), harmonics: device.buffer(copying: harmonics.span, label: "Viewport.SplatHarmonics"), count: splats.count,
            degree: degree, from: origin, within: BoundingBox(splats.lazy.map { splat in origin + SIMD3<Double>(splat.middle) }))
    }
}

extension SplatCloud: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.splats === rhs.splats && lhs.harmonics === rhs.harmonics && (lhs.count, lhs.degree, lhs.origin) == (rhs.count, rhs.degree, rhs.origin) }
}

@MemberwiseInit(.public) public struct ModelCloud: Equatable, Sendable {
    @Init(label: "_") public var cloud: SplatCloud
    public var name: String = ""
    public var group: ModelGroup.ID? = nil
    public var box: BoundingBox? = nil
    public var variance: Float = effect_splats.whole.variance
    public var sprites: effect_sprites = .standard
    public var isHidden: Bool = false
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfacePicture {
    public func splatted(
        _ placed: ModelCloud, cut section: ModelSection = ModelSection(), over scene: (any MTLTexture)? = nil, into picture: any MTLTexture,
        writing results: [effect_sprites_role: any MTLTexture] = [:], graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let cloud = placed.cloud
        let (depth, read) = try depths(graph: &graph)
        let sprites = try graph.buffer(of: effect_sprite.self, count: cloud.count, label: "Viewport.SplatSprites")
        var (splats, drawn) = (effect_splats.whole, placed.sprites)
        (splats.capacity, splats.degree, splats.variance, splats.cut) = (UInt32(clamping: cloud.count), cloud.degree.rawValue, max(0, placed.variance), try section.cut(from: cloud.origin))
        (splats.lower, splats.upper) =
            placed.box.map { box in (packed_float3(SIMD3<Float>(box.minimum - cloud.origin)), packed_float3(SIMD3<Float>(box.maximum - cloud.origin))) } ?? (splats.lower, splats.upper)
        splats.view = try camera.measured(from: cloud.origin).view(of: picture)
        (drawn.capacity, drawn.view) = (splats.capacity, splats.view)
        let seen = Pass.Plan(
            effect_splat_sprites_plan, splats, size: SIMD2(picture.width, picture.height), reading: [effect_splats_role.splats: .buffer(cloud.splats), .harmonics: .buffer(cloud.harmonics)],
            writing: [.sprites: .buffer(sprites)], library: Self.library)
        let painted = Pass.Plan(
            effect_sprites_plan, drawn, reading: [effect_sprites_role.sprites: .buffer(sprites), .scene: scene.map { scene in .texture(scene) }, .depth: .texture(depth)],
            writing: results.merging([.picture: picture]) { _, picture in picture }.mapValues { texture in .texture(texture) }, library: Self.library)
        return [read, .plan(seen), .plan(painted)].compactMap(\.self)
    }
}
