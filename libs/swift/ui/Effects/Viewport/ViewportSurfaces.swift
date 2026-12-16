@unsafe @preconcurrency public import Metal
internal import Rendering

// --- [MODELS] --------------------------------------------------------------------------

public struct ViewportSurfaces: Sendable {
    public let worldPosition: any MTLTexture
    public let worldNormal: any MTLTexture

    public init(worldPosition: any MTLTexture, worldNormal: any MTLTexture) {
        self.worldPosition = worldPosition
        self.worldNormal = worldNormal
    }

    var textures: [any MTLTexture] { [worldPosition, worldNormal] }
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

func viewportResource<Resource>(_ resource: Resource?, _ missing: RenderingError.Resource) throws(RenderingError) -> Resource {
    switch resource {
    case let resource?: resource
    case nil: throw .init(.unavailable(missing))
    }
}
