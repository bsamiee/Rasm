internal import Containers
internal import Effects
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import ViewportLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension viewport_texture {
    public static func repeated(
        every tile: Float, as map: viewport_texture_map = .color, turn: Float = 0, sharpness: Float = 4, shifting: Float = 1, turning: Float = 1, blend: Float = 2, relief: Float = 1, seed: UInt32 = 0,
        on material: UInt32 = viewport_every_surface
    ) -> Self {
        Self(
            camera: .init(), frame: .init(), tile: tile, turn: turn, sharpness: sharpness, shifting: shifting, turning: turning, blend: blend, relief: relief, material: material, map: map, seed: seed)
    }
}

extension ViewportSurfaces {
    public func textured(with picture: any MTLTexture, version: UInt64? = nil, as texture: viewport_texture, on plane: ViewportPlane = .upright, graph: inout PassGraph) throws(RenderingError) -> Self
    {
        let isRaised = [.normal, .signed_normal].contains(texture.map)
        let laid = try graph.texture(.plane(.rgba16Float, over: points.texture.extent), label: "Viewport.Texture")
        let texturing = viewport_texturing(
            texture: try texture.held.with { record throws(RenderingError) in record.camera = try view }, sheet: plane.sheet, scene: (camera.origin.x, camera.origin.y, camera.origin.z),
            columns: UInt32(picture.width), rows: UInt32(picture.height))
        var given = reading([viewport_texture_role.under: isRaised ? nil : color])
        given.updateValue(.texture(picture, version: version), forKey: .init(viewport_texture_role.picture))
        try graph.encode(Pass.Plan(unsafe viewport_texture_plan, texturing, reading: given, writing: writing([viewport_texture_role.result: laid]), library: EffectLibrary.planLibrary))
        var surfaces = self
        (surfaces.normals, surfaces.color) = isRaised ? (laid, color) : (normals, laid)
        return surfaces
    }

    public func boarded(
        _ image: any MTLTexture, on plane: ViewportPlane, as board: viewport_board, over scene: (any MTLTexture)? = nil, before nearest: (any MTLTexture)? = nil, into picture: any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        try RenderingError.requireMatchingExtent([points.texture, scene, nearest].compactMap(\.self), picture, sampling: [image])
        let record = try board.with { board throws(RenderingError) in (board.camera, board.plane) = (try view, try plane.record(from: camera.origin)) }
        let inputs: [viewport_board_role: (any MTLTexture)?] = [.picture: image, .scene: scene, .nearest: nearest]
        return Pass.Plan(unsafe viewport_board_plan, record, reading: reading(inputs), writing: writing([viewport_board_role.result: picture]), library: EffectLibrary.planLibrary)
    }
}
