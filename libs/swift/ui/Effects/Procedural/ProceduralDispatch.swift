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
        let arguments = buffers.compactMap(\.allocation).filter { buffer in !reads.contains { $0 === buffer } && !writes.contains { $0 === buffer } }
        self.usages = (reads + arguments).map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } + writes.map { PassResourceUsage(resource: $0, access: .write(stages: .dispatch)) }
        self.grid = grid
    }

    static func encode(
        _ dispatches: [Self], into graph: inout PassGraph, label: String? = nil, constants: FunctionConstants = [:], marking initialized: (any MTLBuffer)? = nil,
        preserving copies: [(from: any MTLTexture, to: any MTLTexture)] = []
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try RenderingError.require(copies.allSatisfy { from, _ in from.device === device }, .sameDevice)
        try RenderingError.require(copies.allSatisfy { from, to in from.canCopy(to: to) }, .matchingExtent)
        let prepared = try dispatches.map { dispatch throws(RenderingError) in
            try PassResourceUsage.validateTextureBindings(dispatch.usages)
            let pipeline = try EffectLibrary.computePipeline(dispatch.function, device: device, constants: constants)
            let group = try Renderer.threadgroupSize(for: .threads(dispatch.grid), pipeline: pipeline)
            let table = try graph.argumentTable(buffers: dispatch.buffers, textures: dispatch.textures)
            return (pipeline, table, group)
        }
        let marker = initialized.map { PassResourceUsage(resource: $0, access: .write(stages: .blit)) }
        let completion =
            copies.flatMap { from, to in [PassResourceUsage(resource: from, access: .read(stages: .blit)), PassResourceUsage(resource: to, access: .write(stages: .blit))] }
            + [marker].compactMap(\.self)
        try graph.computePass(label: label ?? dispatches.last?.function, usages: dispatches.flatMap(\.usages) + completion) { scope in
            zip(dispatches, prepared).forEach { dispatch, arguments in
                let (pipeline, table, group) = arguments
                scope.encode(accessing: dispatch.usages) { encoder in
                    encoder.setComputePipelineState(pipeline)
                    encoder.setArgumentTable(table)
                    encoder.dispatchThreads(dispatch.grid, threadsPerThreadgroup: group)
                }
            }
            switch (copies.first, initialized) {
            case (nil, nil): break
            default:
                scope.encode(accessing: completion) { encoder in
                    copies.forEach { from, to in encoder.copy(from: from, to: to) }
                    initialized.map { encoder.fill(buffer: $0, range: 0..<MemoryLayout<UInt32>.size, value: 1) }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    internal func validateField(inputs: [any MTLTexture], device: any MTLDevice, formats: [MTLPixelFormat]? = nil, matchingSize: Bool = true) throws(RenderingError) {
        let compatible = [self] + inputs
        try RenderingError.require(compatible.allSatisfy { texture in texture.device === device }, .sameDevice)
        _ = try compatible.map { texture throws(RenderingError) in try RenderingError.require(texture.textureType == .type2D, .textureType(texture.textureType)) }
        try RenderingError.require(!matchingSize || compatible.allSatisfy { texture in texture.width == width && texture.height == height }, .matchingExtent)
        try RenderingError.require(!inputs.contains { input in StorageIdentity.overlaps(input, self) }, .disjointStorage)
        try RenderingError.require(formats?.contains(pixelFormat) ?? true, .pixelFormat(pixelFormat))
    }
}

extension ComputeEffectSession {
    internal func initializationMarker(label: String) throws(RenderingError) -> any MTLBuffer {
        let marker = try makeBuffer(length: MemoryLayout<UInt32>.size, options: .storageModeShared, label: label)
        unsafe marker.contents().storeBytes(of: UInt32.zero, as: UInt32.self)
        return marker
    }
}
