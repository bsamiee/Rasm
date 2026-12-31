internal import Algorithms
internal import Concurrency
internal import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency public import MetalPerformanceShaders
@unsafe @preconcurrency public import MetalPerformanceShadersGraph

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PassGraph {
    public mutating func encode(_ kernel: MPSNDArrayUnaryKernel, from source: MPSNDArray, into target: MPSNDArray) throws(RenderingError) {
        try encodeMPS(kernel, sources: [source], target: target) { encoder in kernel.encode(withMTL4CommandEncoder: encoder, sourceArray: source, destinationArray: target) }
    }

    public mutating func encode(_ kernel: MPSNDArrayMultiaryKernel, from sources: [MPSNDArray], into target: MPSNDArray) throws(RenderingError) {
        try encodeMPS(kernel, sources: sources, target: target) { encoder in kernel.encode(withMTL4CommandEncoder: encoder, sourceArrays: sources, destinationArray: target) }
    }

    public mutating func reshape(_ kernel: MPSNDArrayIdentity, from source: MPSNDArray, into target: MPSNDArray) throws(RenderingError) {
        func count(_ shape: [NSNumber]) -> Int? { shape.lazy.map { Int(exactly: $0) ?? 0 }.tensorCount }
        let shape = target.descriptor().getShape()
        let elements = try RenderingError.require(count(shape), or: .unmet(.matchingExtent))
        try RenderingError.require(elements == count(source.descriptor().getShape()), .matchingExtent)
        try encodeMPS(kernel, sources: [source], target: target) { encoder in kernel.reshape(withMTL4CommandEncoder: encoder, sourceArray: source, shape: shape, destinationArray: target) }
    }

    private mutating func encodeMPS(_ kernel: MPSKernel, sources: [MPSNDArray], target: MPSNDArray, _ encode: (any MTL4ComputeCommandEncoder) -> Void) throws(RenderingError) {
        let device = commandQueue.device
        try RenderingError.require(!sources.isEmpty, .parameters)
        try RenderingError.require(kernel.device === device, .sameDevice)
        func backing(_ array: MPSNDArray, access: ResourceAccess) throws(RenderingError) -> PassResourceUsage {
            try RenderingError.require(array.device === device, .sameDevice)
            let buffer = try RenderingError.require(sequence(first: array, next: \.parent).firstNonNil { $0.userBuffer() }, or: .unmet(.requiredInput))
            return PassResourceUsage(resource: buffer, access: access)
        }
        let reads = try sources.map { source throws(RenderingError) in try backing(source, access: .read(stages: .dispatch)) }
        let write = try backing(target, access: .write(stages: .dispatch))
        try RenderingError.require(!reads.contains { StorageIdentity.overlaps($0.storageRegions, write.storageRegions) }, .disjointStorage)
        try computePass(label: "MPSNDArray", usages: reads + [write]) { scope in encode(scope.encoder) }
        residency.retain(object: kernel)
        residency.retain(object: target)
        sources.forEach { residency.retain(object: $0) }
    }
}

extension Collection where Element == Int {
    var tensorCount: Int? {
        reduce(1 as Int?) { count, axis in
            count.flatMap { previous in
                let (product, overflow) = previous.multipliedReportingOverflow(by: axis)
                return axis > 0 && !overflow ? product : nil
            }
        }
    }
}

extension FrameRing {
    public func run(
        _ executable: MPSGraphExecutable, feeds: [MPSGraphTensor: MPSGraphTensorData], results: [MPSGraphTensorData]? = nil, after producers: [GPUSubmission] = [], retaining owners: [AnyObject] = []
    ) async throws(RenderingError) -> [MPSGraphTensorData] {
        let order = executable.feedTensors ?? []
        let inputs = order.compactMap { feeds[$0] }
        try RenderingError.require(order.count == inputs.count && feeds.count == order.count, .requiredInput)
        return try await run(executable, inputs: inputs, results: results, after: producers, retaining: owners)
    }

    public func run(
        _ executable: MPSGraphExecutable, inputs: [MPSGraphTensorData], results: [MPSGraphTensorData]? = nil, after producers: [GPUSubmission] = [], retaining owners: [AnyObject] = []
    ) async throws(RenderingError) -> [MPSGraphTensorData] {
        try RenderingError.require((inputs + (results ?? [])).allSatisfy { $0.device.metalDevice === device }, .sameDevice)
        try RenderingError.require(executable.feedTensors.map { $0.count == inputs.count } ?? true, .requiredInput)
        try RenderingError.require(results.map { given in executable.targetTensors.map { $0.count == given.count } ?? true } ?? true, .requiredInput)
        try RenderingError.checkCancellation()
        try await recoverFromFault()
        let revision = historyRevision
        try await GPUSubmission.awaitSuccess(of: producers)
        let done = Deferred<Void, RenderingError>()
        let descriptor = MPSGraphExecutableExecutionDescriptor()
        descriptor.completionHandler = { _, error in
            switch error {
            case let error?: done.resolve(with: .failure(.renderFailed(error as NSError)))
            case nil: done.resolve()
            }
        }
        let outputs = try await turn.withLock { () async throws(RenderingError) in
            try requireHistory(revision)
            return executable.runAsync(on: commandQueue, inputs: inputs, results: results, executionDescriptor: descriptor)
        }
        defer { extendLifetime((self, executable, descriptor, inputs, results, outputs, owners)) }
        try await done.wait().get()
        try requireHistory(revision)
        return outputs
    }
}
