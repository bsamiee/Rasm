@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public enum ResourceAccess: Sendable {
    case read(stages: MTLStages)
    case write(stages: MTLStages)
    case readWrite(stages: MTLStages)

    var readStages: MTLStages {
        switch self {
        case .read(let stages), .readWrite(let stages): stages
        case .write: []
        }
    }

    var writeStages: MTLStages {
        switch self {
        case .write(let stages), .readWrite(let stages): stages
        case .read: []
        }
    }

    func staged(in stages: MTLStages) -> Self {
        switch self {
        case .read: .read(stages: stages)
        case .write: .write(stages: stages)
        case .readWrite: .readWrite(stages: stages)
        }
    }
}

public struct PassResourceUsage: Sendable {
    public let resource: any MTLAllocation
    public let access: ResourceAccess
    let storageRegions: [StorageIdentity.Region]

    var stages: MTLStages { access.readStages.union(access.writeStages) }
}

extension PassResourceUsage {
    public init(resource: any MTLAllocation, access: ResourceAccess) { self.init(resource: resource, access: access, storageRegions: StorageIdentity.regions(of: resource)) }

    public init(buffer: any MTLBuffer, offset: Int, length: Int, access: ResourceAccess, alignment: Int = 1) throws(RenderingError) {
        switch (offset, length, alignment) {
        case (0...buffer.length, 0..., 1...) where length <= buffer.length - offset && (buffer.gpuAddress + UInt64(offset)).isMultiple(of: UInt64(alignment)) && length.isMultiple(of: alignment):
            self.init(buffer: buffer, bytes: offset..<(offset + length), access: access)
        default: throw .unmet(.region)
        }
    }

    public init<Arguments: BitwiseCopyable>(arguments _: Arguments.Type, in buffer: any MTLBuffer, at offset: Int, stages: MTLStages) throws(RenderingError) {
        try self.init(buffer: buffer, offset: offset, length: MemoryLayout<Arguments>.size, access: .read(stages: stages), alignment: MemoryLayout<Arguments>.alignment)
    }

    init(buffer: any MTLBuffer, bytes: Range<Int>, access: ResourceAccess) { self.init(resource: buffer, access: access, storageRegions: StorageIdentity.regions(of: buffer, bytes: bytes)) }

    init(attachment texture: any MTLTexture, access: ResourceAccess, level: Int, slice: Int, depthPlane: Int, layers: Int) throws(RenderingError) {
        var region = StorageIdentity.Subresources(texture)
        try RenderingError.require((0..<region.levels.count).contains(level), .region)
        try RenderingError.require(texture.usage == .unknown || texture.usage.contains(.renderTarget), .textureUsage(.renderTarget))
        let mip = region.levels.lowerBound + level
        region.levels = mip..<(mip + 1)
        switch texture.textureType {
        case .type3D:
            let depth = max(1, texture.depth >> level)
            try RenderingError.require(slice == 0 && (0..<depth).contains(depthPlane) && layers <= depth - depthPlane, .region)
            region.depthPlanes = depthPlane..<(depthPlane + layers)
        default:
            try RenderingError.require(depthPlane == 0 && (0..<region.slices.count).contains(slice) && layers <= region.slices.count - slice, .region)
            let baseSlice = region.slices.lowerBound + slice
            region.slices = baseSlice..<(baseSlice + layers)
        }
        self.init(resource: texture, access: access, storageRegions: StorageIdentity.regions(of: texture, subresources: region))
    }

    func staged(in stages: MTLStages) -> Self { Self(resource: resource, access: access.staged(in: stages), storageRegions: storageRegions) }

    static func validate(_ usages: [Self], stages: MTLStages) throws(RenderingError) {
        try RenderingError.require(usages.allSatisfy { usage in stages.isSuperset(of: usage.stages) }, .encoderStages(stages))
    }

    package static func validateTextureBindings(_ usages: [Self]) throws(RenderingError) {
        let conflicts = usages.indices.contains { index in
            usages[index].resource is any MTLTexture && !usages[index].access.writeStages.isEmpty
                && usages.indices.contains { other in other != index && StorageIdentity.overlaps(usages[index].storageRegions, usages[other].storageRegions) }
        }
        try RenderingError.require(!conflicts, .disjointStorage)
    }
}
