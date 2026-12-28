@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Camera {
    func depthState(on device: any MTLDevice) throws(RenderingError) -> RenderState { RenderState(depthStencil: try device.depthStencilState(order.test.compare)) }

    public func depth(of positions: any MTLTexture, in graph: inout PassGraph) throws(RenderingError) -> (texture: any MTLTexture, pass: Pass) {
        let texture = try graph.effectTexture(like: positions, format: .depth32Float, label: "Viewport.Depth", usage: [.renderTarget, .shaderRead])
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.depthAttachment.texture = texture
        descriptor.depthAttachment.loadAction = .dontCare
        descriptor.depthAttachment.storeAction = .store
        let draw = Pass.RenderCommand.draw(
            .functions(vertex: "viewport_fullscreen_vertex", fragment: "viewport_scene_depth", library: .bundle(EffectLibrary.bundle)), .primitives(.triangle, vertexCount: 3),
            fragmentBindings: [.texture(0): .texture(positions), .buffer(0): .value(try view(of: positions))],
            state: RenderState(depthStencil: try positions.device.depthStencilState(.always, writes: true)))
        return (texture, .render(descriptor: descriptor, label: "Viewport.Depth") { draw })
    }
}
