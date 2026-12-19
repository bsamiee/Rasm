internal import Algorithms
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency public import MetalPerformanceShaders

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PassGraph {
    public mutating func encode(_ kernel: MPSNDArrayUnaryKernel, from source: MPSNDArray, into target: MPSNDArray) throws(RenderingError) {
        try encodeMPS(kernel, sources: [source], target: target) { encoder in kernel.encode(withMTL4CommandEncoder: encoder, sourceArray: source, destinationArray: target) }
    }

    public mutating func encode(_ kernel: MPSNDArrayMultiaryKernel, from sources: [MPSNDArray], into target: MPSNDArray) throws(RenderingError) {
        try encodeMPS(kernel, sources: sources, target: target) { encoder in kernel.encode(withMTL4CommandEncoder: encoder, sourceArrays: sources, destinationArray: target) }
    }

    private mutating func encodeMPS(_ kernel: MPSKernel, sources: [MPSNDArray], target: MPSNDArray, _ encode: (any MTL4ComputeCommandEncoder) -> Void) throws(RenderingError) {
        let device = commandQueue.device
        let arrays = sources.map { ($0, ResourceAccess.read(stages: .dispatch)) } + [(target, .write(stages: .dispatch))]
        try RenderingError.require(!sources.isEmpty, .parameters)
        try RenderingError.require(kernel.device === device && arrays.allSatisfy { array, _ in array.device === device }, .sameDevice)
        let usages = try arrays.map { array, access throws(RenderingError) in
            switch sequence(first: array, next: \.parent).firstNonNil({ $0.userBuffer() }) {
            case let buffer?: PassResourceUsage(resource: buffer, access: access)
            case nil: throw .init(.unmet(.requiredInput))
            }
        }
        try computePass(label: "MPSNDArray", usages: usages) { scope in encode(scope.encoder) }
        residency.retainReference(kernel)
        arrays.forEach { array, _ in residency.retainReference(array) }
    }
}
