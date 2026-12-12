internal import Encoding
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [MODELS] --------------------------------------------------------------------------

internal struct ProceduralDispatch {
    let function: String
    let textures: [any MTLTexture]
    let buffers: [BufferBinding]
    let reads: [any MTLAllocation]
    let writes: [any MTLAllocation]
    let grid: MTLSize

    init(_ function: String, output: any MTLTexture, inputs: [any MTLTexture] = [], buffers: [BufferBinding] = [], reads: [any MTLAllocation] = []) {
        self.init(function, textures: [output] + inputs, buffers: buffers, reads: inputs + reads, writes: [output], grid: MTLSize(width: output.width, height: output.height, depth: 1))
    }

    init(_ function: String, textures: [any MTLTexture], buffers: [BufferBinding], reads: [any MTLAllocation], writes: [any MTLAllocation], grid: MTLSize) {
        self.function = function
        self.textures = textures
        self.buffers = buffers
        self.reads = reads
        self.writes = writes
        self.grid = grid
    }

    static func encode(_ dispatches: [Self], into graph: inout PassGraph, marking initialized: (any MTLBuffer)? = nil) throws(DomainError<MetalPipelineReason>) {
        let device = graph.commandQueue.device
        let prepared = try dispatches.map { dispatch throws(DomainError<MetalPipelineReason>) in
            (
                pipeline: try EffectLibrary.computePipeline(dispatch.function, device: device), table: try graph.argumentTable(buffers: dispatch.buffers, textures: dispatch.textures),
                grid: dispatch.grid
            )
        }
        let usages =
            dispatches.flatMap { dispatch in
                dispatch.reads.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } + dispatch.writes.map { PassResourceUsage(resource: $0, access: .write(stages: .dispatch)) }
            } + (initialized.map { [PassResourceUsage(resource: $0, access: .write(stages: .blit))] } ?? [])
        try graph.computePass(label: dispatches.last?.function, usages: usages) { scope in
            prepared.forEach { pipeline, table, grid in
                let width = min(pipeline.threadExecutionWidth, grid.width)
                let height = min(grid.height, max(1, pipeline.threadExecutionWidth / width))
                scope.setComputePipelineState(pipeline)
                scope.setArgumentTable(table)
                scope.dispatchThreads(grid, threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
                scope.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: [.dispatch, .blit])
            }
            _ = initialized.map { scope.fill(buffer: $0, range: 0..<MemoryLayout<UInt32>.size, value: 1) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    internal var proceduralStorage: ObjectIdentifier { parent?.proceduralStorage ?? buffer.map(ObjectIdentifier.init) ?? ObjectIdentifier(self) }

    internal func validateField(inputs: [any MTLTexture], device: any MTLDevice, formats: [MTLPixelFormat]? = nil, matchingSize: Bool = true) throws(DomainError<MetalPipelineReason>) {
        let compatible = [self] + inputs
        let valid =
            device === self.device
            && compatible.allSatisfy { texture in texture.device === device && texture.textureType == .type2D && (!matchingSize || texture.width == width && texture.height == height) }
            && inputs.allSatisfy { input in input.proceduralStorage != proceduralStorage } && (formats?.contains(pixelFormat) ?? true)
        try requireProcedural(valid, subject: label ?? "Procedural field", message: "The destination must be a distinct, compatible 2D texture on the effect's command device")
    }
}

internal func requireProcedural(_ valid: Bool, subject: String, message: String = "Incompatible pass parameters or GPU resources") throws(DomainError<MetalPipelineReason>) {
    switch valid {
    case true: ()
    case false: throw .init(subject: subject, reason: .invalidPassUsage(message))
    }
}

extension ComputeEffectSession {
    internal func initializationMarker(label: String) throws(DomainError<MetalPipelineReason>) -> any MTLBuffer {
        let marker = try makeBuffer(length: MemoryLayout<UInt32>.size, options: .storageModeShared, label: label)
        unsafe marker.contents().storeBytes(of: UInt32.zero, as: UInt32.self)
        return marker
    }
}
