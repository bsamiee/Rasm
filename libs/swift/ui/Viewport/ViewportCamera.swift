internal import Effects
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ViewportCamera: Sendable {
    @Init(label: "_") public var camera: Camera
    public var pixel: Float = 1
    public var jitter: SIMD2<Float> = .zero
    public var tile: (origin: SIMD2<Int>, whole: SIMD2<Int>)? = nil

    public var origin: SIMD3<Double> { camera.origin }

    func measured(from origin: SIMD3<Double>) -> Self { Self(camera.measured(from: origin), pixel: pixel, jitter: jitter, tile: tile) }

    func views(over size: SIMD2<Int>) throws(RenderingError) -> (local: shading_camera_view, whole: shading_camera_view) {
        let (origin, extent) = tile ?? (.zero, size)
        try RenderingError.require(pixel > 0 && pixel.isFinite, .parameters)
        try RenderingError.require(origin.min() >= 0 && all(origin .<= extent &- size) && (tile == nil || extent.max() <= 1 << Float.significandBitCount), .region)
        let whole = try camera.view(width: extent.x, height: extent.y, jitter: jitter)
        let area = SIMD4(lowHalf: SIMD2<Float>(origin), highHalf: SIMD2<Float>(size))
        return (tile == nil ? whole : shading_camera_part(whole, area, UInt32(size.x), UInt32(size.y)), whole)
    }

    // --- [DEPTH]

    public func depth(of positions: any MTLTexture, in graph: inout PassGraph) throws(RenderingError) -> (texture: any MTLTexture, pass: Pass) {
        let texture = try graph.texture(.plane(.depth32Float, over: positions.extent, usage: [.renderTarget, .shaderRead]), label: "Viewport.Depth")
        return (texture, try depths(of: positions, into: texture))
    }

    func depths(of positions: any MTLTexture, into texture: any MTLTexture) throws(RenderingError) -> Pass {
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.depthAttachment.texture = texture
        descriptor.depthAttachment.loadAction = .dontCare
        descriptor.depthAttachment.storeAction = .store
        let draw = Pass.RenderCommand.draw(
            .functions(vertex: "viewport_fullscreen_vertex", fragment: "viewport_scene_depth", library: EffectLibrary.planLibrary), .primitives(.triangle, vertexCount: 3),
            fragmentBindings: [.texture(0): .texture(positions), .buffer(0): .value(try views(over: positions.extent).local)],
            state: RenderState(depthStencil: try positions.device.depthStencilState(.always, writes: true)))
        return .render(descriptor: descriptor, label: "Viewport.Depth") { draw }
    }
}
