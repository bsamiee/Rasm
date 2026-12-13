internal import Algorithms
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency public import MetalPerformanceShaders

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PassGraph {
    public mutating func encode(_ kernel: MPSNDArrayUnaryKernel, from source: MPSNDArray, into target: MPSNDArray) throws(MetalPipelineError) {
        try encodeMPS(kernel, sources: [source], target: target) { encoder in kernel.encode(withMTL4CommandEncoder: encoder, sourceArray: source, destinationArray: target) }
    }

    public mutating func encode(_ kernel: MPSNDArrayMultiaryKernel, from sources: [MPSNDArray], into target: MPSNDArray) throws(MetalPipelineError) {
        try encodeMPS(kernel, sources: sources, target: target) { encoder in kernel.encode(withMTL4CommandEncoder: encoder, sourceArrays: sources, destinationArray: target) }
    }

    private mutating func encodeMPS(_ kernel: MPSKernel, sources: [MPSNDArray], target: MPSNDArray, _ encode: (any MTL4ComputeCommandEncoder) -> Void) throws(MetalPipelineError) {
        let device = commandQueue.device
        let arrays = sources.map { ($0, ResourceAccess.read(stages: .dispatch)) } + [(target, .write(stages: .dispatch))]
        let bindings = arrays.compactMap { array, access in sequence(first: array, next: \.parent).firstNonNil { $0.userBuffer() }.map { ($0, access) } }
        switch bindings.count {
        case arrays.count where !sources.isEmpty && kernel.device === device && bindings.allSatisfy({ buffer, _ in buffer.device === device }):
            let usages = bindings.map { buffer, access in PassResourceUsage(resource: buffer, access: access) }
            try computePass(label: "MPSNDArray", usages: usages) { scope in encode(scope.encoder) }
            residency.retainReference(kernel)
            residency.retainReference(target)
            sources.forEach { residency.retainReference($0) }
        default: throw .init(subject: "MPSNDArray", reason: .invalidPassUsage("MPS requires buffer-backed inputs and an output on this Metal queue's device"))
        }
    }
}
