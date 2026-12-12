internal import Encoding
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

    init(_ label: String, using library: PipelineLibrary, constants: FunctionConstants = [:]) async throws(DomainError<MetalPipelineReason>) {
        self.label = label
        pipeline = try await library.computePipeline(functionName: label, constantValues: constants)
    }

    func encode(
        to target: any MTLTexture, from screen: [any MTLTexture], uniforms: [SIMD4<Float>], into graph: inout PassGraph, tables: [any MTLTexture] = [], optionalScreen: [(any MTLTexture)?] = [],
        acceleration: ViewportAcceleration? = nil
    ) throws(DomainError<MetalPipelineReason>) {
        let images = screen + optionalScreen.compactMap(\.self)
        let inputs = images + tables
        try Self.validate(target: target, inputs: inputs, label: label, device: graph.commandQueue.device, usage: .shaderWrite)
        switch images.first(where: { $0.width != target.width || $0.height != target.height }) {
        case .some: throw .init(subject: label, reason: .invalidPassUsage("Screen textures must match the destination extent"))
        case nil: break
        }
        switch (pipeline.device, acceleration?.structure.device) {
        case (let compiled, _) where compiled !== target.device: throw .init(subject: label, reason: .invalidPassUsage("The pipeline must use the command queue device"))
        case (_, let geometry?) where geometry !== target.device: throw .init(subject: label, reason: .invalidPassUsage("Ray tracing geometry must use the command queue device"))
        default: break
        }
        let uniform = try uniforms.first.map { _ throws(DomainError<MetalPipelineReason>) in
            let constants = try graph.scratch.allocate(uniforms.span)
            return BufferBinding.buffer(constants.buffer, offset: constants.offset)
        }
        let bufferBindings = [uniform, acceleration.map { .resource($0.structure.gpuResourceID) }].compactMap(\.self)
        let textureBindings: [(any MTLTexture)?] = [target] + screen.map(Optional.some) + tables.map(Optional.some) + optionalScreen
        let table = try graph.argumentTable(buffers: bufferBindings, textures: textureBindings)
        let geometry = acceleration.map { scene in [scene.structure as any MTLAllocation] + scene.dependencies } ?? []
        graph.residency.retain(geometry)
        let inputsUsage = inputs.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
        let geometryUsage = geometry.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
        let uses = inputsUsage + geometryUsage + [PassResourceUsage(resource: target, access: .write(stages: .dispatch))]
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

    static func validate(target: any MTLTexture, inputs: [any MTLTexture], label: String, device: any MTLDevice, usage: MTLTextureUsage) throws(DomainError<MetalPipelineReason>) {
        let suitable = target.device === device && target.textureType == .type2D && target.usage.contains(usage)
        let compatible = inputs.allSatisfy { input in input.device === device && input.textureType == .type2D && input !== target && (input.usage == .unknown || input.usage.contains(.shaderRead)) }
        switch suitable && compatible {
        case true: ()
        case false: throw .init(subject: label, reason: .invalidPassUsage("Expected distinct 2D textures on the command queue device with compatible Metal texture usage"))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func viewportResource<Resource>(_ resource: Resource?, label: String) throws(DomainError<MetalPipelineReason>) -> Resource {
    switch resource {
    case let resource?: resource
    case nil: throw .init(subject: label, reason: .resourceCreationFailed(label))
    }
}
