internal import Encoding
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public struct TensorSlice: Sendable {
    public let tensor: any MTLTensor
    public let plane: MTLTensorPlaneType
    public let origin: MTLTensorExtents
    public let extent: MTLTensorExtents
    let type: MTLTensorDataType
    let count: Int
    let storage: (allocation: any MTLAllocation, bytes: Range<Int>?)

    var bytes: Double { Double(count) * Double(type.bits) / Double(UInt8.bitWidth) }

    public init(_ tensor: any MTLTensor, origin: MTLTensorExtents, extent: MTLTensorExtents, plane: MTLTensorPlaneType = .data) throws(RenderingError) {
        let auxiliary = tensor.auxiliaryPlanes.first { held in held.planeType == plane }
        try RenderingError.require(plane == .data || auxiliary != nil, .parameters)
        let whole = tensor.dimensions.extents
        let shape = auxiliary.map { held in zip(whole, held.blockFactors.extents).map(/) } ?? whole
        let type = auxiliary?.dataType ?? tensor.dataType
        let (start, size, packing) = (origin.extents, extent.extents, max(UInt8.bitWidth / type.bits, 1))
        let count = try RenderingError.require(size.tensorCount, or: .unmet(.region))
        let isRanked = start.count == shape.count && size.count == shape.count
        let isPacked = (start.first ?? 0).isMultiple(of: packing) && (size.first ?? packing).isMultiple(of: packing)
        let isInside = zip(zip(start, size), shape).allSatisfy { axis, limit in axis.0 >= 0 && axis.1 <= limit && axis.0 <= limit - axis.1 }
        try RenderingError.require(isRanked && isPacked && isInside, .region)
        (self.tensor, self.plane, self.origin, self.extent, self.type, self.count) = (tensor, plane, origin, extent, type, count)
        let (buffer, offset) = auxiliary.map { held in (held.buffer, held.bufferOffset) } ?? (tensor.buffer, tensor.bufferOffset)
        let strides: [Int]? = auxiliary == nil ? tensor.strides?.extents : nil
        let elements = strides.map { strides -> Range<Int> in
            let first = zip(start, strides).reduce(0) { total, axis in total + axis.0 * axis.1 }
            return first..<zip(size, strides).reduce(first + 1) { total, axis in total + (axis.0 - 1) * axis.1 }
        }
        let bytes = buffer.map { buffer -> Range<Int> in
            let end = elements.map { elements in offset + (elements.upperBound * type.bits + UInt8.bitWidth - 1) / UInt8.bitWidth } ?? buffer.length
            return (offset + (elements?.lowerBound ?? 0) * type.bits / UInt8.bitWidth)..<end
        }
        let allocation: any MTLAllocation = auxiliary?.buffer ?? tensor
        storage = (allocation, bytes)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTensorDataType {
    fileprivate var bits: Int {
        switch self {
        case .int2, .uint2: 2
        case .int4, .uint4, .metalFloat4e2m1: 4
        case .float16, .bfloat16, .int16, .uint16: 16
        case .float32, .int32, .uint32: 32
        default: 8
        }
    }
}
