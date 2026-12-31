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

    public func depth(of positions: any MTLTexture, in graph: inout PassGraph) throws(RenderingError) -> (texture: any MTLTexture, pass: Pass) {
        try ViewportSurfaces.Points.positions(positions).requireGrid()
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

    func views(over size: SIMD2<Int>) throws(RenderingError) -> (local: shading_camera_view, whole: shading_camera_view) {
        let (origin, extent) = tile ?? (.zero, size)
        try RenderingError.require(pixel > 0 && pixel.isFinite && size.min() > 0 && size.max() <= Int(UInt32.max), .parameters)
        let whole = try camera.view(width: extent.x, height: extent.y, jitter: jitter)
        try RenderingError.require(origin.min() >= 0 && all(origin .<= extent &- size), .region)
        let (start, span) = (SIMD2<Float>(origin), SIMD2<Float>(size))
        let exact = SIMD2<Int>(start) == origin && SIMD2<Int>(span) == size && SIMD2<Int>(SIMD2<Float>(extent)) == extent
        try RenderingError.require(exact && SIMD2<Double>(start + span / 2) == SIMD2<Double>(origin) + SIMD2<Double>(size) / 2, .region)
        let local = tile == nil ? whole : shading_camera_part(whole, SIMD4(lowHalf: start, highHalf: span), UInt32(size.x), UInt32(size.y))
        func resolves(_ view: shading_camera_view, at offset: SIMD2<Float>) -> Bool {
            let lens = view.camera.lens
            let pixels = SIMD2(Float(lens.width), Float(lens.height))
            let step = SIMD2<Float>.one.replacing(with: 0, where: span .== 1)
            let first = offset + 0.5
            let last = offset + (span - 0.5)
            func distinct(_ point: SIMD2<Float>, _ other: SIMD2<Float>) -> Bool {
                let sample = shading_camera_plane(lens, point - view.jitter)
                let neighbor = shading_camera_plane(lens, other - view.jitter)
                return sample.isFinite && neighbor.isFinite && all((span .== 1) .| (sample .!= neighbor))
            }
            return shading_camera_exists(lens) && (lens.size / pixels).isFinite && (pixels / lens.size).isFinite && distinct(first, offset + (step + 0.5))
                && distinct(last, offset + (span - step - 0.5))
        }
        try RenderingError.require(resolves(whole, at: start) && (tile == nil || resolves(local, at: .zero)), .region)
        return (local, whole)
    }

    func measured(from origin: SIMD3<Double>) -> Self { Self(camera.measured(from: origin), pixel: pixel, jitter: jitter, tile: tile) }
}
