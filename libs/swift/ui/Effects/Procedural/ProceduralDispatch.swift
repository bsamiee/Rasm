internal import Encoding
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [MODELS] --------------------------------------------------------------------------

internal struct ProceduralDispatch {
    let function: String
    let textures: [any MTLTexture]
    let buffers: [BufferBinding]
    let usages: [PassResourceUsage]
    let grid: MTLSize

    init(_ function: String, output: any MTLTexture, inputs: [any MTLTexture] = [], buffers: [BufferBinding] = [], reads: [any MTLAllocation] = []) {
        self.init(function, textures: [output] + inputs, buffers: buffers, reads: inputs + reads, writes: [output], grid: MTLSize(width: output.width, height: output.height, depth: 1))
    }

    init(_ function: String, textures: [any MTLTexture], buffers: [BufferBinding], reads: [any MTLAllocation], writes: [any MTLAllocation], grid: MTLSize) {
        self.function = function
        self.textures = textures
        self.buffers = buffers
        self.usages = reads.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
            + writes.map { PassResourceUsage(resource: $0, access: .write(stages: .dispatch)) }
        self.grid = grid
    }

    static func encode(
        _ dispatches: [Self], into graph: inout PassGraph, label: String? = nil, constants: FunctionConstants = [:],
        marking initialized: (any MTLBuffer)? = nil, preserving copies: [(from: any MTLTexture, to: any MTLTexture)] = []
    ) throws(DomainError<MetalPipelineReason>) {
        let device = graph.commandQueue.device
        let prepared = try dispatches.map { dispatch throws(DomainError<MetalPipelineReason>) in
            let pipeline = try EffectLibrary.computePipeline(dispatch.function, device: device, constants: constants)
            let group = try Renderer.threadgroupSize(for: .threads(dispatch.grid), pipeline: pipeline, label: dispatch.function)
            let table = try graph.argumentTable(buffers: dispatch.buffers, textures: dispatch.textures)
            return (pipeline, table, group)
        }
        let marker = initialized.map { PassResourceUsage(resource: $0, access: .write(stages: .blit)) }
        let completion = copies.flatMap { from, to in
            [PassResourceUsage(resource: from, access: .read(stages: .blit)), PassResourceUsage(resource: to, access: .write(stages: .blit))]
        } + [marker].compactMap(\.self)
        try graph.computePass(label: label ?? dispatches.last?.function, usages: dispatches.flatMap(\.usages) + completion) { scope in
            zip(dispatches, prepared).forEach { dispatch, arguments in
                let (pipeline, table, group) = arguments
                scope.encode(accessing: dispatch.usages) { encoder in
                    encoder.setComputePipelineState(pipeline)
                    encoder.setArgumentTable(table)
                    encoder.dispatchThreads(dispatch.grid, threadsPerThreadgroup: group)
                }
            }
            if !completion.isEmpty {
                scope.encode(accessing: completion) { encoder in
                    copies.forEach { from, to in encoder.copy(from: from, to: to) }
                    if let initialized { encoder.fill(buffer: initialized, range: 0..<MemoryLayout<UInt32>.size, value: 1) }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    internal func validateField(inputs: [any MTLTexture], device: any MTLDevice, formats: [MTLPixelFormat]? = nil, matchingSize: Bool = true) throws(DomainError<MetalPipelineReason>) {
        let compatible = [self] + inputs
        let valid =
            device === self.device
            && compatible.allSatisfy { texture in texture.device === device && texture.textureType == .type2D && (!matchingSize || texture.width == width && texture.height == height) }
            && inputs.allSatisfy { input in !StorageIdentity.overlaps(input, self) } && (formats?.contains(pixelFormat) ?? true)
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
