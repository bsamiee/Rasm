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

struct ViewportDispatch: Sendable {
    let pipeline: any MTLComputePipelineState
    let label: String

    init(_ label: String, using library: PipelineLibrary, constants: FunctionConstants = [:]) async throws(RenderingError) {
        self.label = label
        pipeline = try await library.computePipeline(functionName: label, constantValues: constants)
    }

    func encode(
        to target: any MTLTexture, from screen: [any MTLTexture], uniforms: [SIMD4<Float>], into graph: inout PassGraph, tables: [any MTLTexture] = [], optionalScreen: [(any MTLTexture)?] = [],
        acceleration: ViewportAcceleration? = nil
    ) throws(RenderingError) {
        let images = screen + optionalScreen.compactMap(\.self)
        let inputs = images + tables
        try Self.validate(target: target, inputs: inputs, device: graph.commandQueue.device, usage: .shaderWrite)
        switch images.first(where: { $0.width != target.width || $0.height != target.height }) {
        case .some: throw .init(.unmet(.matchingExtent))
        case nil: break
        }
        switch (pipeline.device, acceleration?.structure.device) {
        case (let compiled, _) where compiled !== target.device: throw .init(.unmet(.sameDevice))
        case (_, let geometry?) where geometry !== target.device: throw .init(.unmet(.sameDevice))
        default: break
        }
        let constants = try uniforms.first.map { _ throws(RenderingError) in try graph.scratch.allocate(uniforms.span) }
        let bufferBindings: [BufferBinding] = [constants.map { .buffer($0.buffer, offset: $0.offset) }, acceleration.map { .resource($0.structure.gpuResourceID) }].compactMap(\.self)
        let textureBindings: [(any MTLTexture)?] = [target] + screen.map(Optional.some) + tables.map(Optional.some) + optionalScreen
        let table = try graph.argumentTable(buffers: bufferBindings, textures: textureBindings)
        let geometry = acceleration.map { scene in [scene.structure as any MTLAllocation] + scene.dependencies } ?? []
        let reads: [any MTLAllocation] = inputs + geometry + [constants?.buffer].compactMap(\.self)
        let uses = reads.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } + [PassResourceUsage(resource: target, access: .write(stages: .dispatch))]
        let threads = MTLSize(width: target.width, height: target.height, depth: 1)
        try graph.computePass(label: label, usages: uses) { scope in
            scope.setComputePipelineState(pipeline)
            scope.setArgumentTable(table)
            scope.dispatchThreads(threads, threadsPerThreadgroup: threadgroup(for: threads))
        }
    }

    func threadgroup(for grid: MTLSize) -> MTLSize {
        let width = pipeline.threadExecutionWidth
        let rows = min(grid.height, max(1, pipeline.maxTotalThreadsPerThreadgroup / width))
        return MTLSize(width: width, height: rows, depth: 1)
    }

    static func validate(target: any MTLTexture, inputs: [any MTLTexture], device: any MTLDevice, usage: MTLTextureUsage) throws(RenderingError) {
        try RenderingError.require(target.device === device && inputs.allSatisfy { input in input.device === device }, .sameDevice)
        try RenderingError.require(target.textureType == .type2D, .textureType(target.textureType))
        try RenderingError.require(target.usage.contains(usage), .textureUsage(target.usage))
        _ = try inputs.map { input throws(RenderingError) in
            try RenderingError.require(input.textureType == .type2D, .textureType(input.textureType))
            try RenderingError.require(input.usage == .unknown || input.usage.contains(.shaderRead), .textureUsage(input.usage))
        }
        try RenderingError.require(!inputs.contains { input in StorageIdentity.overlaps(input, target) }, .disjointStorage)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func viewportResource<Resource>(_ resource: Resource?, _ missing: RenderingError.Resource) throws(RenderingError) -> Resource {
    switch resource {
    case let resource?: resource
    case nil: throw .init(.unavailable(missing))
    }
}
