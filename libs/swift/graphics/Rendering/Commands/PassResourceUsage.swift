internal import MemberwiseInit
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ResourceAccess: Equatable, Sendable {
    public var reads: MTLStages = []
    public var writes: MTLStages = []

    public static func read(stages: MTLStages) -> Self { Self(reads: stages) }
    public static func write(stages: MTLStages) -> Self { Self(writes: stages) }
    public static func readWrite(stages: MTLStages) -> Self { Self(reads: stages, writes: stages) }

    var stages: MTLStages { reads.union(writes) }
    var textureUsage: MTLTextureUsage { [reads.isEmpty ? [] : .shaderRead, writes.isEmpty ? [] : .shaderWrite] }

    func staged(in stages: MTLStages) -> Self { Self(reads: reads.isEmpty ? [] : stages, writes: writes.isEmpty ? [] : stages) }

    mutating func formUnion(_ other: Self) {
        reads.formUnion(other.reads)
        writes.formUnion(other.writes)
    }
}

public struct PassResourceUsage: Sendable {
    public let resource: any MTLAllocation
    public let access: ResourceAccess
    let storageRegions: [StorageIdentity.Region]
}

extension PassResourceUsage {
    public init(resource: any MTLAllocation, access: ResourceAccess) { self.init(resource: resource, access: access, storageRegions: StorageIdentity.regions(of: resource)) }

    public init(buffer: any MTLBuffer, offset: Int, length: Int, access: ResourceAccess, alignment: Int = 1) throws(RenderingError) {
        switch (offset, length, alignment) {
        case (0...buffer.length, 0..., 1...)
        where length <= buffer.length - offset && UInt64(offset + length) <= .max - buffer.gpuAddress && (buffer.gpuAddress + UInt64(offset)).isMultiple(of: UInt64(alignment))
            && length.isMultiple(of: alignment):
            self.init(buffer: buffer, bytes: offset..<(offset + length), access: access)
        default: throw .unmet(.region)
        }
    }

    public init<Arguments: BitwiseCopyable>(arguments _: Arguments.Type, in buffer: any MTLBuffer, at offset: Int, stages: MTLStages) throws(RenderingError) {
        try self.init(buffer: buffer, offset: offset, length: MemoryLayout<Arguments>.size, access: .read(stages: stages), alignment: MemoryLayout<Arguments>.alignment)
    }

    public init(slice: TensorSlice, access: ResourceAccess) {
        let region = StorageIdentity.region(of: slice.storage.allocation, bytes: slice.storage.bytes, origin: ObjectIdentifier(slice.tensor))
        self.init(resource: slice.tensor, access: access, storageRegions: [region])
    }

    init(buffer: any MTLBuffer, bytes: Range<Int>, access: ResourceAccess) { self.init(resource: buffer, access: access, storageRegions: StorageIdentity.regions(of: buffer, bytes: bytes)) }

    public init(subresource texture: any MTLTexture, access: ResourceAccess, level: Int = 0, slice: Int = 0, depthPlane: Int = 0, layers: Int = 1) throws(RenderingError) {
        var region = StorageIdentity.Subresources(texture)
        try RenderingError.require((0..<region.levels.count).contains(level) && layers > 0, .region)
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

    package func staged(in stages: MTLStages) -> Self { Self(resource: resource, access: access.staged(in: stages), storageRegions: storageRegions) }

    static func validate(_ usages: [Self], stages: MTLStages, device: (any MTLDevice)? = nil) throws(RenderingError) {
        try RenderingError.require(usages.allSatisfy { usage in stages.isSuperset(of: usage.access.stages) }, .encoderStages(stages))
        try RenderingError.require(device.map { device in usages.allSatisfy { usage in usage.resource.owningDevice.map { $0 === device } ?? true } } ?? true, .sameDevice)
    }

    static func validateTextureBindings(_ usages: [Self]) throws(RenderingError) {
        let conflicts = usages.indices.contains { index in
            let written = usages[index]
            return !written.access.writes.isEmpty
                && usages.indices.contains { other in
                    let peer = usages[other]
                    return other != index && !peer.access.stages.isEmpty && (written.resource is any MTLTexture || peer.resource is any MTLTexture)
                        && StorageIdentity.overlaps(written.storageRegions, peer.storageRegions)
                }
        }
        try RenderingError.require(!conflicts, .disjointStorage)
    }
}
