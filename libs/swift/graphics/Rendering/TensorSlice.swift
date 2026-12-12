public import Encoding
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

public struct TensorSlice: Sendable {
    public let tensor: any MTLTensor
    public let plane: MTLTensorPlaneType
    public let origin: MTLTensorExtents
    public let extent: MTLTensorExtents
    fileprivate let type: MTLTensorDataType
    fileprivate let count: Int

    public init(_ tensor: any MTLTensor, origin: MTLTensorExtents, extent: MTLTensorExtents, plane: MTLTensorPlaneType = .data) throws(DomainError<MetalPipelineReason>) {
        let shape = tensor.dimensions.extents
        let (planeShape, type): ([Int], MTLTensorDataType) =
            switch plane {
            case .data: (shape, tensor.dataType)
            default:
                switch tensor.auxiliaryPlanes.first(where: { $0.planeType == plane }) {
                case let auxiliary?: (zip(shape, auxiliary.blockFactors.extents).map(/), auxiliary.dataType)
                case nil: throw .init(subject: "TensorSlice", reason: .invalidPassUsage("Tensor does not contain the requested plane"))
                }
            }
        let start = origin.extents
        let size = extent.extents
        let packing =
            switch type {
            case .int2, .uint2: 4
            case .int4, .uint4, .metalFloat4e2m1: 2
            default: 1
            }
        let count = size.reduce(1 as Int?) { count, axis in
            count.flatMap { count in
                let (total, overflow) = count.multipliedReportingOverflow(by: axis)
                return overflow ? nil : total
            }
        }
        switch count {
        case let count?
        where start.count == planeShape.count && size.count == planeShape.count && (start.first ?? 0).isMultiple(of: packing) && (size.first ?? packing).isMultiple(of: packing)
            && zip(zip(start, size), planeShape).allSatisfy({ axis, limit in (1...limit).contains(axis.1) && (0...(limit - axis.1)).contains(axis.0) }):
            self.tensor = tensor
            self.plane = plane
            self.origin = origin
            self.extent = extent
            self.type = type
            self.count = count
        default: throw .init(subject: "TensorSlice", reason: .invalidPassUsage("Slice bounds or packed byte alignment do not match the plane"))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PassGraph {
    public mutating func copy(from source: TensorSlice, to target: TensorSlice) throws(DomainError<MetalPipelineReason>) {
        let device = commandQueue.device
        switch source.tensor.device === device && target.tensor.device === device && source.type == target.type && source.count == target.count {
        case true: ()
        case false: throw .init(subject: "TensorCopy", reason: .invalidPassUsage("Tensor slices need the queue's device, equal element counts and compatible types"))
        }
        let usages = [PassResourceUsage(resource: source.tensor, access: .read(stages: .blit)), PassResourceUsage(resource: target.tensor, access: .write(stages: .blit))]
        try computePass(label: "Tensor copy", usages: usages) { scope in
            scope.encoder.copy(
                sourceTensor: source.tensor, sourceOrigin: source.origin, sourceDimensions: source.extent, sourcePlane: source.plane, destinationTensor: target.tensor,
                destinationOrigin: target.origin, destinationDimensions: target.extent, destinationPlane: target.plane)
        }
    }
}
