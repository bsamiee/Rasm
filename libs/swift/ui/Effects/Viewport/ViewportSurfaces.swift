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
    _ pipeline: any MTLComputePipelineState, to target: any MTLTexture, from screen: [any MTLTexture], uniforms: [SIMD4<Float>], device: any MTLDevice, tables: [any MTLTexture] = [],
    optionalScreen: [any MTLTexture] = [], acceleration: ViewportAcceleration? = nil
) throws(RenderingError) -> Pass {
    let images = screen + optionalScreen
    let inputs = images + tables
    try validateViewportTextures(target: target, inputs: inputs, device: device, usage: .shaderWrite)
    try RenderingError.require(images.allSatisfy { $0.width == target.width && $0.height == target.height }, .matchingExtent)
    try RenderingError.require(pipeline.device === target.device && (acceleration?.structure.device ?? target.device) === target.device, .sameDevice)
    let textureBindings = ([target] + screen + tables + optionalScreen).enumerated().map { index, texture in (Pass.Binding.texture(index), Pass.Argument.texture(texture)) }
    let uniformBinding: [(Pass.Binding, Pass.Argument)] = uniforms.isEmpty ? [] : [(.buffer(0), .array(uniforms))]
    let accelerationBinding: [(Pass.Binding, Pass.Argument)] =
        acceleration.map { scene in
            [
                (
                    .accelerationStructure(uniforms.isEmpty ? 0 : 1),
                    .accelerationStructure(scene.structure, accesses: scene.dependencies.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) })
                )
            ]
        } ?? []
    return Pass(
        pipeline: pipeline, bindings: Dictionary(uniqueKeysWithValues: textureBindings + uniformBinding + accelerationBinding),
        grid: .threads(MTLSize(width: target.width, height: target.height, depth: 1)))
}

func validateViewportTextures(target: any MTLTexture, inputs: [any MTLTexture], device: any MTLDevice, usage: MTLTextureUsage) throws(RenderingError) {
    try RenderingError.require(target.device === device && inputs.allSatisfy { input in input.device === device }, .sameDevice)
    try RenderingError.require(target.textureType == .type2D, .textureType(target.textureType))
    try RenderingError.require(target.usage.contains(usage), .textureUsage(target.usage))
    switch inputs.first(where: { $0.textureType != .type2D }) {
    case let invalid?: throw .init(.unmet(.textureType(invalid.textureType)))
    case nil: ()
    }
    switch inputs.first(where: { $0.usage != .unknown && !$0.usage.contains(.shaderRead) }) {
    case let invalid?: throw .init(.unmet(.textureUsage(invalid.usage)))
    case nil: ()
    }
    try RenderingError.require(!inputs.contains { input in StorageIdentity.overlaps(input, target) }, .disjointStorage)
}

func viewportResource<Resource>(_ resource: Resource?, _ missing: RenderingError.Resource) throws(RenderingError) -> Resource {
    switch resource {
    case let resource?: resource
    case nil: throw .init(.unavailable(missing))
    }
}
