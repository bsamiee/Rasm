internal import Containers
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
        let colors: Int = Self.bands(to: degree) * SIMD3<Float>.scalarCount * MemoryLayout<Float16>.stride
        try RenderingError.require(
            count > 0 && origin.isFinite && rows.device === harmonics.device && rows.length / MemoryLayout<effect_splat>.stride >= count && harmonics.length / colors >= count, .parameters)
        (self.rows, self.harmonics, self.count, self.degree, self.origin) = (rows, harmonics, count, degree, origin)
    }

    public init(_ splats: [effect_splat], harmonics: [SIMD3<Float>], degree: Int, from origin: SIMD3<Double> = .zero, on device: any MTLDevice) throws(RenderingError) {
        let colors: [Float16] = harmonics.flatMap { color in [Float16(color.x), Float16(color.y), Float16(color.z)] }
        let isHeld = splats.allSatisfy(\.isDrawable) && colors.allSatisfy(\.isFinite)
        try RenderingError.require(none: effect_splats.refusals(of: Double(degree), at: \.degree))
        try RenderingError.require(isHeld && harmonics.count == splats.count * Self.bands(to: degree), .parameters)
        try self.init(
            rows: device.buffer(copying: splats.span, label: "Viewport.Splats"), harmonics: device.buffer(copying: colors.span, label: "Viewport.SplatHarmonics"), count: splats.count, degree: degree,
            from: origin)
    }

    private static func bands(to degree: Int) -> Int { (degree + 1) * (degree + 1) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_splat {
    public init(center: SIMD3<Float>, opacity: Float, axes: simd_float3x3) {
        let (first, second, third) = axes.columns
        self.init(center: packed_float3(center), opacity: max(min(opacity, 1), 0), axes: (packed_float3(first), packed_float3(second), packed_float3(third)))
    }

    fileprivate var isDrawable: Bool { [center, axes.0, axes.1, axes.2].allSatisfy { way in SIMD3<Float>(way).isFinite } && (0...1).contains(opacity) }
}

extension ViewportSurfaces {
    public func splatted(
        _ cloud: ViewportSplats, as splats: effect_splats = .whole, drawn sprites: effect_sprites = .standard, cut section: ViewportSection? = nil, over scene: (any MTLTexture)? = nil,
        into picture: any MTLTexture, writing results: [effect_sprites_role: any MTLTexture] = [:]
    ) throws(RenderingError) -> [Pass] {
        let (view, capacity) = (try camera.measured(from: cloud.origin).views(over: picture.extent).local, UInt32(clamping: cloud.count))
        let placed = try splats.with { splats throws(RenderingError) in
            (splats.capacity, splats.degree, splats.view) = (capacity, UInt32(cloud.degree), view)
            splats.cut = try section?.record(seen: view, from: cloud.origin).cut ?? splats.cut
        }
        let drawn = sprites.with { sprites in (sprites.capacity, sprites.view) = (capacity, view) }
        return try withDepths { _, depths in
            Pass.transient(bytes: cloud.count * MemoryLayout<effect_sprite>.stride, label: "Viewport.SplatSprites") { rows in
                Pass.plan(
                    Pass.Plan(
                        unsafe effect_splat_sprites_plan, placed, size: picture.extent, reading: [effect_splats_role.splats: .buffer(cloud.rows), .harmonics: .buffer(cloud.harmonics)],
                        writing: [.sprites: .buffer(rows)], library: EffectLibrary.planLibrary))
                Pass.plan(
                    Pass.Plan(
                        unsafe effect_sprites_plan, drawn, reading: [effect_sprites_role.sprites: .buffer(rows), .scene: scene.map { scene in .texture(scene) }, .depth: .texture(depths)],
                        writing: results.merging([.picture: picture]) { _, picture in picture }.mapValues { texture in .texture(texture) }, library: EffectLibrary.planLibrary))
            }
        }
    }
}
