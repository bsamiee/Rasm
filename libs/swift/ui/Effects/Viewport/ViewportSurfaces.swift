@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportSurfaces: Sendable {
    public let worldPosition: any MTLTexture
    public let worldNormal: any MTLTexture

    public init(worldPosition: any MTLTexture, worldNormal: any MTLTexture) {
        self.worldPosition = worldPosition
        self.worldNormal = worldNormal
    }

    var textures: [any MTLTexture] { [worldPosition, worldNormal] }

    public static func depth(of positions: any MTLTexture, camera: ViewportCamera, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let depth = try viewportRenderTexture(positions, format: .depth32Float)
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.depthAttachment.texture = depth
        descriptor.depthAttachment.loadAction = .dontCare
        descriptor.depthAttachment.storeAction = .store
        let draw = Pass.RenderCommand.draw(
            .functions(vertex: "viewport_fullscreen_vertex", fragment: "viewport_scene_depth", library: .bundle(EffectLibrary.bundle)), .primitives(.triangle, vertexCount: 3),
            fragmentBindings: Pass.bindings([positions], buffers: [.value(camera.uniforms)]), depthStencil: try viewportDepthState(on: positions.device, comparing: .always, writes: true))
        try EffectLibrary.encode([.render(descriptor: descriptor, label: "Viewport.Depth", [draw])], into: &graph)
        return depth
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func viewportComputePass(
    _ pipeline: any MTLComputePipelineState, to target: any MTLTexture, from screen: [any MTLTexture], uniforms: Pass.Argument?, device: any MTLDevice, tables: [any MTLTexture] = [],
    optionalScreen: [any MTLTexture] = [], acceleration: ViewportAcceleration? = nil, arguments: [Pass.Argument] = []
) throws(RenderingError) -> Pass {
    let images = screen + optionalScreen
    try target.validateWrite(inputs: images + tables, device: device, matchingSize: false)
    try RenderingError.require(images.allSatisfy { $0.width == target.width && $0.height == target.height }, .matchingExtent)
    try RenderingError.require(pipeline.device === target.device && (acceleration?.structure.device ?? target.device) === target.device, .sameDevice)
    let structure = acceleration.map { scene in
        Pass.Argument.accelerationStructure(scene.structure, accesses: scene.dependencies.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) })
    }
    return Pass(pipeline: pipeline, bindings: Pass.bindings([target] + screen + tables + optionalScreen, buffers: [uniforms, structure].compactMap(\.self) + arguments))
}

func viewportDepthState(on device: any MTLDevice, comparing: MTLCompareFunction = .lessEqual, writes: Bool = false) throws(RenderingError) -> any MTLDepthStencilState {
    let descriptor = MTLDepthStencilDescriptor()
    descriptor.depthCompareFunction = comparing
    descriptor.isDepthWriteEnabled = writes
    return try viewportResource(device.makeDepthStencilState(descriptor: descriptor), .depthStencilState)
}

func viewportPass(to target: any MTLTexture, load: MTLLoadAction, behind depth: any MTLTexture) throws(RenderingError) -> sending MTL4RenderPassDescriptor {
    try RenderingError.require(depth.pixelFormat.isDepth, .pixelFormat(depth.pixelFormat))
    let descriptor = MTL4RenderPassDescriptor.color(target, load: load)
    descriptor.depthAttachment.texture = depth
    descriptor.depthAttachment.loadAction = .load
    descriptor.depthAttachment.storeAction = .store
    return descriptor
}

func viewportResource<Resource>(_ resource: Resource?, _ missing: RenderingError.Resource) throws(RenderingError) -> Resource {
    switch resource {
    case let resource?: resource
    case nil: throw .init(.unavailable(missing))
    }
}
