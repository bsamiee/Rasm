internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import ViewportLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

extension viewport_terrain: CameraRecord { public static let function = "viewport_terrain_drawn" }

public struct ViewportTerrain: Sendable {
    private enum Ceilings {}

    public let heights: any MTLTexture
    private let record: viewport_terrain

    public init(_ heights: any MTLTexture, on plane: ViewportPlane, cell: SIMD2<Float>, rise: Float = 1, steps: Int = 192, object: UInt32 = 0, material: UInt32 = 0) throws(RenderingError) {
        try RenderingError.require(cell.min() > 0 && cell.max().isFinite && rise.isFinite && rise >= 0, .parameters)
        try RenderingError.require(1...Int(viewport_terrain_most_steps) ~= steps, .capacity(steps, limit: Int(viewport_terrain_most_steps)))
        self.heights = heights
        record = viewport_terrain(
            camera: .init(), plane: plane.uniforms, cell: cell, rise: rise, steps: UInt32(steps), identity: viewport_identity(object: object, material: material, cut: 0))
    }

    // --- [SURFACES]

    public func mapped(into surface: ViewportSurfaces) throws(RenderingError) -> Pass { try written("viewport_terrain_mapped", record, into: surface, reading: [heights]) }

    public func ceilings(session: ComputeEffectSession, in graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let highest = try graph.effectTexture(like: heights, format: .r32Float, label: "Viewport.TerrainCeiling")
        let pyramid = try session.pyramid(of: Ceilings.self, width: heights.width, height: heights.height, pixelFormat: .r32Float, in: graph)
        try graph.encode(EffectLibrary.pass("viewport_terrain_ceiling", textures: [highest, heights], buffers: []), label: "Viewport.TerrainCeiling")
        try graph.encode(try ImagePyramid.passes(of: highest, into: pyramid.levels, reduction: .maximum), label: "Viewport.TerrainCeiling")
        return pyramid.texture
    }

    public func drawn(under ceilings: any MTLTexture, camera: Camera, into surface: ViewportSurfaces) throws(RenderingError) -> Pass {
        try written(viewport_terrain.function, try record.seen(from: camera, in: surface.worldPosition), into: surface, reading: [heights, ceilings])
    }

    private func written(_ function: String, _ ground: viewport_terrain, into surface: ViewportSurfaces, reading pictures: [(any MTLTexture)?]) throws(RenderingError) -> Pass {
        let targets: [(any MTLTexture)?] = [surface.worldPosition, surface.worldNormal, surface.identity]
        try surface.worldPosition.requireFormat(in: [.rgba32Float, .rgba16Float])
        try surface.worldPosition.requireExtent(of: targets.compactMap(\.self))
        return EffectLibrary.pass(function, textures: targets + pictures, buffers: [.value(ground)])
    }

    // --- [EXPOSURE]

    public func exposed(
        _ surface: ViewportSurfaces, under ceilings: any MTLTexture, to suns: [viewport_sun] = [], exposure: viewport_exposure = .standard, camera: Camera, into target: any MTLTexture, total: any MTLTexture,
        adding previous: (any MTLTexture)? = nil
    ) throws(RenderingError) -> Pass {
        let most = Int(viewport_exposure_most_rays)
        try RenderingError.require(suns.count <= most, .capacity(suns.count, limit: most))
        try target.requireExtent(of: ([total, previous] + surface.textures).compactMap(\.self))
        try total.requireFormat(in: [.rg32Float])
        let settings = try exposure.seen(from: camera, in: target).with { $0.suns = UInt32(suns.count) }
        return EffectLibrary.pass(
            "viewport_terrain_exposed", textures: [target, total] + surface.textures + [previous, heights, ceilings],
            buffers: [.value(settings), .value(record), .array(suns.isEmpty ? [viewport_sun()] : suns)])
    }
}
