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

    public init(_ tensor: any MTLTensor, origin: MTLTensorExtents, extent: MTLTensorExtents, plane: MTLTensorPlaneType = .data) throws(RenderingError) {
        let auxiliary = tensor.auxiliaryPlanes.first { held in held.planeType == plane }
        try RenderingError.require(plane == .data || auxiliary != nil, .parameters)
        let whole = tensor.dimensions.extents
        let shape =
            try auxiliary.map { held throws(RenderingError) in
                let factors = held.blockFactors.extents
                try RenderingError.require(factors.count == whole.count && zip(whole, factors).allSatisfy { side, factor in factor > 0 && side.isMultiple(of: factor) }, .parameters)
                return zip(whole, factors).map(/)
            } ?? whole
        let type = auxiliary?.dataType ?? tensor.dataType
        try RenderingError.require(type.bits > 0, .parameters)
        let (start, size, packing) = (origin.extents, extent.extents, max(UInt8.bitWidth / type.bits, 1))
        let count = try RenderingError.require(size.tensorCount, or: .unmet(.region))
        let isRanked = start.count == shape.count && size.count == shape.count
        let isPacked = (start.first ?? 0).isMultiple(of: packing) && (size.first ?? packing).isMultiple(of: packing)
        let isInside = zip(zip(start, size), shape).allSatisfy { axis, limit in axis.0 >= 0 && axis.1 <= limit && axis.0 <= limit - axis.1 }
        try RenderingError.require(isRanked && isPacked && isInside, .region)
        (self.tensor, self.plane, self.origin, self.extent, self.type, self.count) = (tensor, plane, origin, extent, type, count)
        switch auxiliary {
        case let held?:
            let bytes = try held.buffer.map { buffer throws(RenderingError) in try buffer.region(offset: held.bufferOffset) }
            storage = (held.buffer ?? tensor, bytes)
        case nil:
            let bytes = tensor.storageBytes(origin: start, extent: size)
            try RenderingError.require(tensor.buffer == nil || bytes != nil, .region)
            storage = (tensor, bytes)
        }
    }

    var bytes: Double { Double(count) * Double(type.bits) / Double(UInt8.bitWidth) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTensor {
    func storageBytes(origin: [Int], extent: [Int]) -> Range<Int>? {
        let base = bufferOffset
        switch (buffer, strides?.extents) {
        case (let buffer?, let strides?) where (0...buffer.length).contains(base) && dataType.bits > 0:
            let valid =
                origin.count == strides.count && extent.count == strides.count
                && origin.indices.allSatisfy { axis in origin[axis] >= 0 && extent[axis] > 0 && origin[axis] <= Int.max - extent[axis] && strides[axis] >= 0 }
            let (bits, byte) = (Int128(dataType.bits), Int128(UInt8.bitWidth))
            let capacity = Int128(buffer.length - base) * byte / bits
            func position(last: Bool) -> Int128 {
                origin.indices.reduce(Int128.zero) { index, axis in
                    let coordinate = origin[axis] + (last ? extent[axis] - 1 : 0)
                    return min(capacity, index + Int128(coordinate) * Int128(strides[axis]))
                }
            }
            let last = valid ? position(last: true) : capacity
            return last < capacity ? (base + Int(position(last: false) * bits / byte))..<(base + Int((last * bits + bits + byte - 1) / byte)) : nil
        case (let buffer?, nil) where (0...buffer.length).contains(base): return base..<buffer.length
        default: return nil
        }
    }
}

extension MTLTensorDataType {
    var bits: Int {
        switch self {
        case .int2, .uint2: 2
        case .int4, .uint4, .metalFloat4e2m1: 4
        case .float16, .bfloat16, .int16, .uint16: 16
        case .float32, .int32, .uint32: 32
        case .int8, .uint8, .metalFloat8e4m3, .metalFloat8e5m2, .metalFloat8ue8m0: 8
        case .none: 0
        @unknown default: 0
        }
    }
}
