@unsafe @preconcurrency internal import Metal

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pass.Draw {
    func usages() throws(RenderingError) -> [PassResourceUsage] {
        func require(_ count: Int = 0, from start: Int = 0) throws(RenderingError) { try RenderingError.require(start >= 0 && count >= 0 && count <= Int(UInt32.max) - start, .parameters) }
        switch self {
        case .primitives(_, let count, let start, let instances, let baseInstance):
            try require(count, from: start)
            try require(instances, from: baseInstance)
            return []
        case .indexed(_, let type, let buffer, let indices, let instances, let baseVertex, let baseInstance):
            try require(instances, from: baseInstance)
            try RenderingError.require(Int32(exactly: baseVertex) != nil, .parameters)
            return [try PassResourceUsage(buffer: buffer, bytes: type.bytes(of: indices, in: buffer), access: .read(stages: .vertex))]
        case .indirect(_, let arguments, let offset): return [try PassResourceUsage(arguments: MTLDrawPrimitivesIndirectArguments.self, in: arguments, at: offset, stages: .vertex)]
        case .indexedIndirect(_, let type, let buffer, let indices, let arguments, let offset):
            return [
                try PassResourceUsage(buffer: buffer, bytes: type.bytes(of: indices, in: buffer), access: .read(stages: .vertex)),
                try PassResourceUsage(arguments: MTLDrawIndexedPrimitivesIndirectArguments.self, in: arguments, at: offset, stages: .vertex)
            ]
        case .batch(let draws): return try draws.map { draw throws(RenderingError) in try draw.usages() }.flatMap(\.self)
        }
    }

    func encode(in encoder: any MTL4RenderCommandEncoder) {
        switch self {
        case .primitives(let primitive, let count, let start, let instances, let baseInstance):
            encoder.drawPrimitives(primitiveType: primitive, vertexStart: start, vertexCount: count, instanceCount: instances, baseInstance: baseInstance)
        case .indexed(let primitive, let type, let buffer, let indices, let instances, let baseVertex, let baseInstance):
            encoder.drawIndexedPrimitives(
                primitiveType: primitive, indexCount: indices.count, indexType: type, indexBuffer: buffer.gpuAddress + UInt64(indices.lowerBound * type.stride),
                indexBufferLength: indices.count * type.stride, instanceCount: instances, baseVertex: baseVertex, baseInstance: baseInstance)
        case .indirect(let primitive, let arguments, let offset): encoder.drawPrimitives(primitiveType: primitive, indirectBuffer: arguments.gpuAddress + UInt64(offset))
        case .indexedIndirect(let primitive, let type, let buffer, let indices, let arguments, let offset):
            encoder.drawIndexedPrimitives(
                primitiveType: primitive, indexType: type, indexBuffer: buffer.gpuAddress + UInt64(indices.lowerBound * type.stride), indexBufferLength: indices.count * type.stride,
                indirectBuffer: arguments.gpuAddress + UInt64(offset))
        case .batch(let draws): draws.forEach { $0.encode(in: encoder) }
        }
    }
}

extension Pass.MeshGrid {
    func encode(_ groups: (mesh: MTLSize, object: MTLSize), in encoder: any MTL4RenderCommandEncoder) {
        switch self {
        case .threads(let threads): encoder.drawMeshThreads(threadsPerGrid: threads, threadsPerObjectThreadgroup: groups.object, threadsPerMeshThreadgroup: groups.mesh)
        case .threadgroups(let count): encoder.drawMeshThreadgroups(threadgroupsPerGrid: count, threadsPerObjectThreadgroup: groups.object, threadsPerMeshThreadgroup: groups.mesh)
        case .indirect(let buffer, let offset):
            encoder.drawMeshThreadgroups(indirectBuffer: buffer.gpuAddress + UInt64(offset), threadsPerObjectThreadgroup: groups.object, threadsPerMeshThreadgroup: groups.mesh)
        }
    }

    func launch(
        on pipeline: any MTLRenderPipelineState, mesh: MTLSize?, object: MTLSize?, hasObject: Bool
    ) throws(RenderingError) -> (groups: (mesh: MTLSize, object: MTLSize), fetched: [PassResourceUsage]) {
        let limit = pipeline.device.maxThreadsPerThreadgroup
        func resolved(_ stated: MTLSize?, _ required: MTLSize?, most: Int) throws(RenderingError) -> MTLSize {
            let size = stated ?? required ?? MTLSize(width: min(most, limit.width), height: 1, depth: 1)
            try RenderingError.require(size.fits(most, within: limit) && (required.map { $0.sides == size.sides } ?? true), .parameters)
            return size
        }
        let groups = (
            mesh: try resolved(mesh, pipeline.requiredThreadsPerMeshThreadgroup.nonempty, most: pipeline.maxTotalThreadsPerMeshThreadgroup),
            object: try hasObject ? resolved(object, pipeline.requiredThreadsPerObjectThreadgroup.nonempty, most: pipeline.maxTotalThreadsPerObjectThreadgroup) : .one
        )
        let unit = hasObject ? groups.object : groups.mesh
        func accepts(_ count: MTLSize, partial: Bool = false) -> Bool {
            count.isCountable(by: partial ? .one : unit) && (hasObject || count.width <= pipeline.maxTotalThreadgroupsPerMeshGrid / count.height / count.depth)
        }
        switch self {
        case .threads(let threads):
            try RenderingError.require(threads.isCountable(), .parameters)
            let drawn = hasObject ? (threads.sides &- 1) / unit.sides &+ 1 : threads.sides / unit.sides
            try RenderingError.require(accepts(MTLSize(drawn), partial: hasObject), .parameters)
            return (groups, [])
        case .threadgroups(let count):
            try RenderingError.require(accepts(count), .parameters)
            return (groups, [])
        case .indirect(let arguments, let offset):
            try RenderingError.require(pipeline.device.supportsFamily(.apple9), .deviceFamily(.apple9))
            try RenderingError.require(arguments.device === pipeline.device, .sameDevice)
            return (groups, [try PassResourceUsage(arguments: MTLDispatchThreadgroupsIndirectArguments.self, in: arguments, at: offset, stages: hasObject ? .object : .mesh)])
        }
    }
}
