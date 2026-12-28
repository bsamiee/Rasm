internal import Effects
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import ViewportLayout

// --- [PRESETS] -------------------------------------------------------------------------

extension viewport_texture {
    public static func repeated(every tile: Float, as map: viewport_texture_map = .color) -> Self {
        Self(
            camera: .init(), frame: .init(), tile: tile, turn: 0, sharpness: 4, shifting: 1, turning: 1, blend: 2, relief: 1, material: viewport_every_surface, map: map, seed: 0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ViewportSurfaces {
    public func textured(
        with picture: any MTLTexture, version: UInt64? = nil, as texture: viewport_texture, on plane: ViewportPlane = .upright, graph: inout PassGraph
    ) throws(RenderingError) -> Self {
        let size = SIMD2(points.texture.width, points.texture.height)
        let isRaised = [.normal, .signed_normal].contains(texture.map)
        let laid = try Self.plane(.rgba16Float, size, label: "Viewport.Texture", graph: &graph)
        var record = texture.held
        record.camera = try camera.view(of: laid)
        let texturing = viewport_texturing(
            texture: record, sheet: plane.sheet, scene: (camera.origin.x, camera.origin.y, camera.origin.z), columns: UInt32(picture.width), rows: UInt32(picture.height))
        let own: [SurfaceRole: Pass.Plan.Resource?] = [
            SurfaceRole(viewport_texture_role.picture): .texture(picture, version: version),
            SurfaceRole(viewport_texture_role.under): isRaised ? nil : color.map { color in .texture(color) }
        ]
        try graph.encode(
            Pass.Plan(
                unsafe viewport_texture_plan, texturing, size: size, reading: bound.merging(own) { _, own in own }, writing: writing([viewport_texture_role.result: laid]), library: Self.library))
        var surfaces = self
        surfaces.normals = isRaised ? laid : normals
        surfaces.color = isRaised ? color : laid
        return surfaces
    }
}
