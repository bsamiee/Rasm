@unsafe @preconcurrency internal import Metal

// --- [TYPES] ---------------------------------------------------------------------------

enum Transfer: Sendable {
    case texture(any MTLTexture, to: any MTLTexture, at: MTLOrigin?)
    case buffer(any MTLBuffer, from: Int, to: any MTLBuffer, at: Int, size: Int)
    case tensor(TensorSlice, to: TensorSlice)
    case fill(any MTLBuffer, range: Range<Int>, value: UInt8)

    var label: String {
        switch self {
        case .texture: "Texture copy"
        case .buffer: "Buffer copy"
        case .tensor: "Tensor copy"
        case .fill: "Buffer fill"
        }
    }

    var bytes: Int {
        switch self {
        case .texture(_, let target, _): target.allocatedSize
        case .buffer(_, _, _, _, let size): size
        case .tensor(_, let target): target.tensor.allocatedSize
        case .fill(_, let range, _): range.count
        }
    }

    // --- [ACCESSES]

    func usages() throws(RenderingError) -> [PassResourceUsage] {
        let (read, written) = (ResourceAccess.read(stages: .blit), ResourceAccess.write(stages: .blit))
        switch self {
        case .texture(let source, let target, let origin):
            switch origin {
            case let origin?: try RenderingError.require(source.fits(target, at: origin), .region)
            case nil: try RenderingError.require(source.canCopy(to: target), .parameters)
            }
            return [PassResourceUsage(resource: source, access: read), PassResourceUsage(resource: target, access: written)]
        case .buffer(let source, let start, let target, let offset, let size):
            let usages = [
                try PassResourceUsage(buffer: source, offset: start, length: size, access: read), try PassResourceUsage(buffer: target, offset: offset, length: size, access: written)
            ]
            try RenderingError.require(!StorageIdentity.overlaps(usages[0].storageRegions, usages[1].storageRegions), .disjointStorage)
            return size == 0 ? [] : usages
        case .tensor(let source, let target):
            try RenderingError.require(source.type == target.type && source.count == target.count, .parameters)
            return [PassResourceUsage(resource: source.tensor, access: read), PassResourceUsage(resource: target.tensor, access: written)]
        case .fill(let buffer, let range, _):
            let usage = try PassResourceUsage(buffer: buffer, offset: range.lowerBound, length: range.count, access: written)
            return range.isEmpty ? [] : [usage]
        }
    }

    // --- [ENCODING]

    func encode(in encoder: any MTL4ComputeCommandEncoder) {
        switch self {
        case .texture(let source, let target, nil): encoder.copy(sourceTexture: source, destinationTexture: target)
        case .texture(let source, let target, let origin?):
            encoder.copy(
                sourceTexture: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: source.wholeSize, destinationTexture: target, destinationSlice: 0,
                destinationLevel: 0, destinationOrigin: origin)
        case .buffer(let source, let start, let target, let offset, let size):
            encoder.copy(sourceBuffer: source, sourceOffset: start, destinationBuffer: target, destinationOffset: offset, size: size)
        case .tensor(let source, let target):
            encoder.copy(
                sourceTensor: source.tensor, sourceOrigin: source.origin, sourceDimensions: source.extent, sourcePlane: source.plane, destinationTensor: target.tensor,
                destinationOrigin: target.origin, destinationDimensions: target.extent, destinationPlane: target.plane)
        case .fill(let buffer, let range, let value): encoder.fill(buffer: buffer, range: range, value: value)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    var wholeSize: MTLSize { MTLSize(width: width, height: height, depth: depth) }

    fileprivate func fits(_ target: any MTLTexture, at origin: MTLOrigin) -> Bool {
        let (start, room) = (SIMD3(origin.x, origin.y, origin.z), target.wholeSize.sides)
        return pixelFormat == target.pixelFormat && all(start .>= .zero) && all(start &+ wholeSize.sides .<= room) && !StorageIdentity.overlaps(self, target)
    }
}
