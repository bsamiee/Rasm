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
        func count(_ shape: [NSNumber]) throws(RenderingError) -> Int { try RenderingError.require(shape.lazy.map { Int(exactly: $0) ?? 0 }.tensorCount, or: .unmet(.matchingExtent)) }
        let shape = target.descriptor().getShape()
        try RenderingError.require(count(shape) == count(source.descriptor().getShape()), .matchingExtent)
        try encodeMPS(kernel, sources: [source], target: target) { encoder in kernel.reshape(withMTL4CommandEncoder: encoder, sourceArray: source, shape: shape, destinationArray: target) }
    }

    private mutating func encodeMPS(_ kernel: MPSKernel, sources: [MPSNDArray], target: MPSNDArray, _ encode: (any MTL4ComputeCommandEncoder) -> Void) throws(RenderingError) {
        let device = commandQueue.device
        try RenderingError.require(!sources.isEmpty, .parameters)
        try RenderingError.require(kernel.device === device, .sameDevice)
        func backing(_ array: MPSNDArray, access: ResourceAccess) throws(RenderingError) -> PassResourceUsage {
            try RenderingError.require(array.device === device, .sameDevice)
            let root = try sequence(first: array, next: \.parent).folded(from: array) { _, ancestor throws(RenderingError) in
                try RenderingError.require(!(ancestor is MPSTemporaryNDArray), .requiredInput)
                return ancestor
            }
            let buffer = try RenderingError.require(root.userBuffer(), or: .unmet(.requiredInput))
            return PassResourceUsage(resource: buffer, access: access)
        }
        let write = try backing(target, access: .write(stages: .dispatch))
        let reads = try sources.map { source throws(RenderingError) in
            let read = try backing(source, access: .read(stages: .dispatch))
            try RenderingError.require(!StorageIdentity.overlaps(read.storageRegions, write.storageRegions), .disjointStorage)
            return read
        }
        try computePass(label: kernel.label ?? String(describing: MPSNDArray.self), usages: reads + [write]) { scope in
            scope.retain(object: kernel)
            scope.retain(object: target)
            sources.forEach { scope.retain(object: $0) }
            encode(scope.encoder)
        }
    }
}

extension Collection where Element == Int {
    var tensorCount: Int? {
        reduce(Optional(1)) { count, axis in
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
        try RenderingError.require(Set(order).count == feeds.count, .requiredInput)
        let inputs = try order.map { tensor throws(RenderingError) in try RenderingError.require(feeds[tensor], or: .unmet(.requiredInput)) }
        return try await run(executable, inputs: inputs, results: results, after: producers, retaining: owners)
    }

    public func run(
        _ executable: MPSGraphExecutable, inputs: [MPSGraphTensorData], results: [MPSGraphTensorData]? = nil, after producers: [GPUSubmission] = [], retaining owners: [AnyObject] = []
    ) async throws(RenderingError) -> [MPSGraphTensorData] {
        try RenderingError.require(chain(inputs, results ?? []).allSatisfy { $0.device.metalDevice === device }, .sameDevice)
        try RenderingError.require(executable.feedTensors.map { $0.count == inputs.count } ?? true, .requiredInput)
        try RenderingError.require(results.map { given in executable.targetTensors.map { $0.count == given.count } ?? true } ?? true, .requiredInput)
        try RenderingError.checkCancellation()
        try await recoverFromFault()
        let revision = historyRevision
        try await GPUSubmission.awaitSuccess(of: producers)
        return try await execute(at: revision) { finish in
            final class Outputs { var tensors: [MPSGraphTensorData] = [] }
            let outputs = Outputs()
            let descriptor = MPSGraphExecutableExecutionDescriptor()
            descriptor.completionHandler = { completed, error in withExtendedLifetime((executable, inputs, results, owners, outputs, completed)) { finish(error as NSError?) } }
            outputs.tensors = executable.runAsync(on: commandQueue, inputs: inputs, results: results, executionDescriptor: descriptor)
            return outputs.tensors
        }
    }
}
