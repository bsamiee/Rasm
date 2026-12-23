internal import IOSurface
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

package enum StorageIdentity: Hashable {
    case allocation(ObjectIdentifier)
    case surface(id: IOSurfaceID, plane: Int)
    case heap(ObjectIdentifier)
    case metalFX(ObjectIdentifier)

    struct Subresources: Hashable, Sendable {
        let texture: ObjectIdentifier
        var levels: Range<Int>
        var slices: Range<Int>
        var depthPlanes: Range<Int>?

        init(_ texture: any MTLTexture) {
            let parent = texture.parent.map(Self.init)
            let level = (parent?.levels.lowerBound ?? 0) + texture.parentRelativeLevel
            let slice = (parent?.slices.lowerBound ?? 0) + texture.parentRelativeSlice
            let faces =
                switch texture.textureType {
                case .typeCube, .typeCubeArray: 6
                default: 1
                }
            self.texture = parent?.texture ?? ObjectIdentifier(texture)
            levels = level..<(level + texture.mipmapLevelCount)
            slices = slice..<(slice + texture.arrayLength * faces)
            depthPlanes = nil
        }
    }

    struct AutomaticAllocation: Hashable {
        let resource: any MTLResource

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.resource === rhs.resource }

        func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(resource)) }
    }

    struct Region: Hashable {
        let origin: ObjectIdentifier
        var bytes: Range<Int>?
        var subresources: Subresources?
        var automaticBacking: AutomaticAllocation?

        func overlaps(_ other: Self) -> Bool {
            switch (automaticBacking, other.automaticBacking, bytes, other.bytes, subresources, other.subresources) {
            case _ where bytes?.isEmpty == true || other.bytes?.isEmpty == true: false
            case (let left?, let right?, _, _, _, _) where left != right: left.resource.isAliasable() || right.resource.isAliasable()
            case (_, _, let left?, let right?, _, _) where !left.overlaps(right): false
            case (_, _, _, _, let left?, let right?) where left.texture == right.texture:
                left.levels.overlaps(right.levels) && left.slices.overlaps(right.slices) && (left.depthPlanes.flatMap { a in right.depthPlanes.map { a.overlaps($0) } } ?? true)
            default: true
            }
        }
    }

    static func region(of allocation: any MTLAllocation, subresources: Subresources? = nil, bytes: Range<Int>? = nil) -> (Self, Region) {
        let root = storage(of: allocation)
        let rootID = ObjectIdentifier(root)
        let resource = root as? any MTLResource
        let texture = subresources ?? (allocation as? any MTLTexture).map(Subresources.init)
        let origin = texture?.texture ?? ObjectIdentifier(allocation)
        switch (root as? any MTLHeap ?? resource?.heap, resource) {
        case (let heap?, let resource?) where resource.storageMode != .memoryless:
            let heapID = ObjectIdentifier(heap)
            switch heap.type {
            case .placement:
                let start = resource.heapOffset
                let size = resource.allocatedSize
                let interval: Range<Int>? =
                    switch (start, size) {
                    case (0...heap.size, 1...) where size <= heap.size - start: bytes.map { (start + $0.lowerBound)..<(start + $0.upperBound) } ?? (start..<(start + size))
                    default: nil
                    }
                return (.heap(heapID), Region(origin: origin, bytes: interval, subresources: texture))
            case .automatic: return (.heap(heapID), Region(origin: origin, bytes: bytes, subresources: texture, automaticBacking: AutomaticAllocation(resource: resource)))
            default: return (.allocation(rootID), Region(origin: origin, bytes: bytes, subresources: texture))
            }
        case (.some, nil): return (.heap(rootID), Region(origin: origin))
        default:
            let surface = (root as? any MTLTexture).flatMap { texture in texture.iosurface.map { Self.surface(id: IOSurfaceGetID($0), plane: texture.iosurfacePlane) } }
            return (surface ?? .allocation(rootID), Region(origin: origin, bytes: bytes, subresources: texture))
        }
    }

    static func regions(of allocation: any MTLAllocation, subresources: Subresources? = nil, bytes: Range<Int>? = nil) -> [(Self, Region)] {
        let auxiliary = (allocation as? any MTLTensor)?.auxiliaryPlanes.compactMap(\.buffer) ?? []
        return [region(of: allocation, subresources: subresources, bytes: bytes)] + auxiliary.map { region(of: $0) }
    }

    package static func overlaps(_ first: any MTLAllocation, _ second: any MTLAllocation) -> Bool { overlaps(regions(of: first), regions(of: second)) }

    static func overlaps(_ source: [(Self, Region)], _ target: [(Self, Region)]) -> Bool {
        source.contains { left, leftRegion in target.contains { right, rightRegion in left == right && leftRegion.overlaps(rightRegion) } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func storage(of resource: any MTLAllocation) -> any MTLAllocation {
    switch resource as? any MTLTexture {
    case let texture?:
        switch texture.parent {
        case let parent?: storage(of: parent)
        case nil: texture.buffer ?? resource
        }
    case nil: (resource as? any MTLTensor)?.buffer ?? resource
    }
}

extension MTLAllocation {
    package var owningDevice: (any MTLDevice)? {
        switch self {
        case let resource as any MTLResource: resource.device
        case let heap as any MTLHeap: heap.device
        case let pipeline as any MTLComputePipelineState: pipeline.device
        case let pipeline as any MTLRenderPipelineState: pipeline.device
        case let pipeline as any MTL4MachineLearningPipelineState: pipeline.device
        default: nil
        }
    }
}

extension MTLTexture {
    package func canCopy(to target: any MTLTexture) -> Bool {
        device === target.device && !isFramebufferOnly && !target.isFramebufferOnly && storageMode != .memoryless && target.storageMode != .memoryless && width == target.width
            && height == target.height && depth == target.depth && pixelFormat == target.pixelFormat && textureType == target.textureType && sampleCount == target.sampleCount
            && arrayLength == target.arrayLength && mipmapLevelCount == target.mipmapLevelCount && !StorageIdentity.overlaps(self, target)
    }
}
