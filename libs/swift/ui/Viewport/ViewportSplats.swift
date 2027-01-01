internal import Containers
internal import Effects
public import EffectsLayout
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportSplats: Sendable {
    public let rows: any MTLBuffer
    public let harmonics: any MTLBuffer
    public let count: Int
    public let degree: Int
    public let origin: SIMD3<Double>
    fileprivate let colorBytes: Int

    public init(rows: any MTLBuffer, harmonics: any MTLBuffer, count: Int, degree: Int, from origin: SIMD3<Double> = .zero) throws(RenderingError) {
        try RenderingError.require(rows.device === harmonics.device, .sameDevice)
        colorBytes = try Self.coefficients(for: count, degree: degree) * MemoryLayout<[3 of Float16]>.stride
        try RenderingError.require(origin.isFinite && rows.length / MemoryLayout<effect_splat>.stride >= count && harmonics.length >= colorBytes, .parameters)
        (self.rows, self.harmonics, self.count, self.degree, self.origin) = (rows, harmonics, count, degree, origin)
    }

    public init(_ splats: [effect_splat], harmonics: [SIMD3<Float>], degree: Int? = nil, from origin: SIMD3<Double> = .zero, on device: any MTLDevice) throws(RenderingError) {
        let degree = degree ?? (Int(Double(harmonics.count / max(splats.count, 1)).squareRoot()) - 1)
        let count = try Self.coefficients(for: splats.count, degree: degree)
        try RenderingError.require(harmonics.count == count && origin.isFinite && splats.allSatisfy(\.isDrawable) && harmonics.allSatisfy { color in SIMD3<Float16>(color).isFinite }, .parameters)
        let colors = harmonics.lazy.map { color -> [3 of Float16] in [Float16(color.x), Float16(color.y), Float16(color.z)] }
        try self.init(
            rows: device.buffer(copying: splats.span, label: "Viewport.Splats"), harmonics: device.buffer(packing: colors, label: "Viewport.SplatHarmonics"), count: splats.count, degree: degree,
            from: origin)
    }

    private static func coefficients(for count: Int, degree: Int) throws(RenderingError) -> Int {
        try RenderingError.require(none: effect_splats.refusals(of: Double(degree), at: \.degree))
        try RenderingError.require((1...1 << 28).contains(count), .parameters)
        return count * (degree + 1) * (degree + 1)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_splat {
    public init(center: SIMD3<Float>, opacity: Float, axes: simd_float3x3) {
        let (first, second, third) = axes.columns
        self.init(center: packed_float3(center), opacity: opacity.isFinite ? min(max(opacity, 0), 1) : opacity, axes: (packed_float3(first), packed_float3(second), packed_float3(third)))
    }

    fileprivate var isDrawable: Bool { [center, axes.0, axes.1, axes.2].allSatisfy { way in SIMD3<Float>(way).isFinite } && (0...1).contains(opacity) }
}

extension ViewportSurfaces {
    public func splatted(
        _ cloud: ViewportSplats, as splats: effect_splats = .whole, drawn sprites: effect_sprites = .standard, cut section: ViewportSection? = nil, over scene: (any MTLTexture)? = nil,
        into picture: any MTLTexture, writing results: [effect_sprites_role: any MTLTexture] = [:]
    ) throws(RenderingError) -> [Pass] {
        let outputs: Set<effect_sprites_role> = [.picture, .nearest, .surface, .motion, .identity]
        try RenderingError.require(outputs.isSuperset(of: results.keys) && (results[.picture] == nil || results[.picture] === picture), .parameters)
        try RenderingError.require(cloud.rows.device === picture.device, .sameDevice)
        let inputs = [points.texture, scene].compactMap(\.self)
        try RenderingError.requireMatchingExtent(inputs + results.values, picture)
        try RenderingError.require(all(SIMD3<Float>(splats.lower) .<= SIMD3<Float>(splats.upper)), .parameters)
        try RenderingError.require(none: effect_sprites.refusals(of: Double(sprites.tiles), at: \.tiles))
        try RenderingError.require(picture.extent.max() <= Int(shading_grid_longest_side), .region)
        let entries = min(Int(UInt32.max), picture.device.maxBufferLength / MemoryLayout<SIMD2<UInt32>>.stride)
        let limit = min(picture.device.maxBufferLength / MemoryLayout<effect_sprite>.stride, entries / Int(sprites.tiles))
        try RenderingError.require(cloud.count <= limit, .capacity(cloud.count, limit: limit))
        let bytes = cloud.count * MemoryLayout<effect_sprite>.stride
        var targets = results
        targets[.picture] = picture
        try picture.requireFormat(.rgba16Float)
        try targets[.nearest]?.requireFormat(.r32Float)
        try targets[.motion]?.requireFormat(.rg16Float)
        try targets[.surface]?.requireFormat(.rgba16Float)
        try targets[.identity]?.requireFormat(.r32Uint)
        try RenderingError.requireDisjoint(inputs, from: picture)
        let output = targets.mapValues { texture in Pass.Plan.Resource.texture(texture) }
        let (view, capacity) = (try camera.views(over: picture.extent, from: cloud.origin).local, UInt32(cloud.count))
        let placed = try splats.with { splats throws(RenderingError) in
            (splats.capacity, splats.degree, splats.view) = (capacity, UInt32(cloud.degree), view)
            splats.cut = try section?.record(seen: view, from: cloud.origin).cut ?? splats.cut
        }
        let drawn = sprites.with { sprites in (sprites.capacity, sprites.view) = (capacity, view) }
        return try withDepths { _, depths in
            Pass.transient(bytes: bytes, label: "Viewport.SplatSprites") { rows in
                Pass.plan(
                    Pass.Plan(
                        unsafe effect_splat_sprites_plan, placed, size: picture.extent,
                        reading: [
                            effect_splats_role.splats: .buffer(cloud.rows, length: cloud.count * MemoryLayout<effect_splat>.stride), .harmonics: .buffer(cloud.harmonics, length: cloud.colorBytes)
                        ], writing: [.sprites: .buffer(rows, length: bytes)], library: EffectLibrary.planLibrary))
                Pass.plan(
                    Pass.Plan(
                        unsafe effect_sprites_plan, drawn, size: picture.extent,
                        reading: [effect_sprites_role.sprites: .buffer(rows, length: bytes), .scene: scene.map { scene in .texture(scene) }, .depth: .texture(depths)], writing: output,
                        library: EffectLibrary.planLibrary))
            }
        }
    }
}
