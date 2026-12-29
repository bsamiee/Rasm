internal import Effects
public import EffectsLayout
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportSplats: Sendable {
    public let rows: any MTLBuffer
    public let harmonics: any MTLBuffer
    public let count: Int
    public let degree: Int
    public let origin: SIMD3<Double>

    public init(rows: any MTLBuffer, harmonics: any MTLBuffer, count: Int, degree: Int, from origin: SIMD3<Double> = .zero) throws(RenderingError) {
        try RenderingError.require(none: effect_splats.refusals(of: Double(degree), at: \.degree))
        let color = SIMD3<Float>.scalarCount * MemoryLayout<Float16>.stride
        let colors: Int = (degree + 1) * (degree + 1) * color
        try RenderingError.require(count > 0 && rows.length / MemoryLayout<effect_splat>.stride >= count && harmonics.length / colors >= count, .parameters)
        (self.rows, self.harmonics, self.count, self.degree, self.origin) = (rows, harmonics, count, degree, origin)
    }

    public init(_ splats: [effect_splat], harmonics: [SIMD3<Float>], degree: Int, from origin: SIMD3<Double> = .zero, on device: any MTLDevice) throws(RenderingError) {
        let colors: [Float16] = harmonics.flatMap { color in [Float16(color.x), Float16(color.y), Float16(color.z)] }
        try self.init(
            rows: device.buffer(copying: splats.span, label: "Viewport.Splats"), harmonics: device.buffer(copying: colors.span, label: "Viewport.SplatHarmonics"), count: splats.count, degree: degree,
            from: origin)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_splat {
    public init(center: SIMD3<Float>, opacity: Float, axes: simd_float3x3) {
        let (first, second, third) = axes.columns
        self.init(center: packed_float3(center), opacity: min(max(0, opacity), 1), axes: (packed_float3(first), packed_float3(second), packed_float3(third)))
    }
}

extension ViewportSurfaces {
    public func splatted(
        _ cloud: ViewportSplats, as splats: effect_splats = .whole, drawn sprites: effect_sprites = .standard, over scene: (any MTLTexture)? = nil, into picture: any MTLTexture,
        writing results: [effect_sprites_role: any MTLTexture] = [:], graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let depth = try depths(graph: &graph)
        let rows = try graph.buffer(of: effect_sprite.self, count: cloud.count, label: "Viewport.SplatSprites")
        var (placed, drawn) = (splats, sprites)
        (placed.capacity, placed.degree, placed.view) = (UInt32(clamping: cloud.count), UInt32(cloud.degree), try camera.measured(from: cloud.origin).view(of: picture))
        (drawn.capacity, drawn.view) = (placed.capacity, placed.view)
        let seen = Pass.Plan(
            unsafe effect_splat_sprites_plan, placed, size: SIMD2(picture.width, picture.height), reading: [effect_splats_role.splats: .buffer(cloud.rows), .harmonics: .buffer(cloud.harmonics)],
            writing: [.sprites: .buffer(rows)], library: Self.library)
        let painted = Pass.Plan(
            unsafe effect_sprites_plan, drawn, reading: [effect_sprites_role.sprites: .buffer(rows), .scene: scene.map { scene in .texture(scene) }, .depth: .texture(depth)],
            writing: results.merging([.picture: picture]) { _, picture in picture }.mapValues { texture in .texture(texture) }, library: Self.library)
        return [.plan(seen), .plan(painted)]
    }
}
