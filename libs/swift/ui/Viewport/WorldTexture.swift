internal import Containers
internal import Effects
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import ViewportLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension viewport_texture {
    fileprivate var raisesNormals: Bool {
        switch map {
        case .normal, .signed_normal: true
        case .color, .opaque: false
        }
    }

    public static func repeated(
        every tile: SIMD2<Float>, as map: viewport_texture_map = .color, turn: Float = 0, sharpness: Float = 4, shifting: Float = 1, turning: Float = 1, blend: Float = 2, relief: Float = 1,
        seed: UInt32 = 0, on material: UInt32 = viewport_every_surface
    ) -> Self {
        Self(
            camera: .init(), frame: .init(), tile: tile, turn: turn, sharpness: sharpness, shifting: shifting, turning: turning, blend: blend, relief: relief, material: material, map: map, seed: seed)
    }
}

extension ViewportSurfaces {
    public func textured(
        with picture: any MTLTexture, version: UInt64? = nil, as texture: viewport_texture, on plane: ViewportPlane = .upright, into result: any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        let under = texture.raisesNormals ? nil : color
        try requireTargets([result], reading: [under], sampling: [picture])
        let record = try texture.held.with { record throws(RenderingError) in record.camera = try view }
        let origin = camera.origin
        try RenderingError.require(record.tile.isFinite && record.turn.isFinite && ((origin - plane.origin) / Double(record.tile.min())).isFinite, .parameters)
        let texturing = viewport_texturing(texture: record, sheet: plane.sheet, scene: (origin.x, origin.y, origin.z), columns: UInt32(picture.width), rows: UInt32(picture.height))
        var given = surfaceInputs
        given[.init(viewport_texture_role.picture)] = .texture(picture, version: version)
        given[.init(viewport_texture_role.under)] = under.map { texture in .texture(texture) }
        return Pass.Plan(unsafe viewport_texture_plan, texturing, reading: given, writing: writing([viewport_texture_role.result: result]), library: EffectLibrary.planLibrary)
    }

    public func textured(with picture: any MTLTexture, version: UInt64? = nil, as texture: viewport_texture, on plane: ViewportPlane = .upright, graph: inout PassGraph) throws(RenderingError) -> Self
    {
        let laid = try graph.texture(.plane(.rgba16Float, over: points.texture.extent), label: "Viewport.Texture")
        try graph.encode(textured(with: picture, version: version, as: texture, on: plane, into: laid))
        var surfaces = self
        (surfaces.normals, surfaces.color) = texture.raisesNormals ? (laid, color) : (normals, laid)
        return surfaces
    }

    public func boarded(
        _ image: any MTLTexture, on plane: ViewportPlane, as board: viewport_board, over scene: (any MTLTexture)? = nil, before nearest: (any MTLTexture)? = nil, into picture: any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        try requireTargets([picture], reading: [scene, nearest], sampling: [image])
        let record = try board.with { board throws(RenderingError) in (board.camera, board.plane) = (try view, try plane.record(from: camera.origin)) }
        let inputs: [viewport_board_role: (any MTLTexture)?] = [.picture: image, .scene: scene, .nearest: nearest]
        return Pass.Plan(unsafe viewport_board_plan, record, reading: reading(inputs), writing: writing([viewport_board_role.result: picture]), library: EffectLibrary.planLibrary)
    }
}
