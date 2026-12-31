internal import IOSurface
@unsafe @preconcurrency public import Metal
internal import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

package enum StorageIdentity: Hashable, Sendable {
    case allocation(ObjectIdentifier)
    case surface(id: IOSurfaceID, plane: Int)
    case heap(ObjectIdentifier)

    struct Subresources: Hashable, Sendable {
        let texture: ObjectIdentifier
        var levels: Range<Int>
        var slices: Range<Int>
        var depthPlanes: Range<Int>?

        init(_ texture: any MTLTexture) {
            let parent = texture.parent.map(Self.init)
            let level = (parent?.levels.lowerBound ?? 0) + texture.parentRelativeLevel
            let slice = (parent?.slices.lowerBound ?? 0) + texture.parentRelativeSlice
            self.texture = parent?.texture ?? ObjectIdentifier(texture)
            levels = level..<(level + texture.mipmapLevelCount)
            slices = slice..<(slice + texture.sliceCount)
        }

        func overlaps(_ other: Self) -> Bool {
            let sharesDepth = depthPlanes.flatMap { planes in other.depthPlanes.map(planes.overlaps) } ?? true
            return texture != other.texture || (levels.overlaps(other.levels) && slices.overlaps(other.slices) && sharesDepth)
        }
    }

    struct AutomaticAllocation: Hashable, Sendable {
        private let id: ObjectIdentifier
        private weak let resource: (any MTLResource)?

        init(_ resource: any MTLResource) {
            id = ObjectIdentifier(resource)
            self.resource = resource
        }

        var isAliasable: Bool { resource?.isAliasable() ?? true }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    struct Region: Hashable, Sendable {
        let storage: StorageIdentity
        let origin: ObjectIdentifier
        var bytes: Range<Int>?
        var subresources: Subresources?
        var automaticBacking: AutomaticAllocation?

        func overlaps(_ other: Self) -> Bool {
            switch (automaticBacking, other.automaticBacking) {
            case _ where storage != other.storage || bytes?.isEmpty == true || other.bytes?.isEmpty == true: false
            case (let left?, let right?) where left != right: left.isAliasable || right.isAliasable
            default: (bytes.flatMap { range in other.bytes.map(range.overlaps) } ?? true) && (subresources.flatMap { part in other.subresources.map(part.overlaps) } ?? true)
            }
        }

        func subtracting(_ written: Self) -> [Self] {
            let isPlaced = automaticBacking == written.automaticBacking && (written.bytes == nil || bytes != nil)
            let isAlike = written.subresources.map { part in part.texture == subresources?.texture && (part.depthPlanes == nil || subresources?.depthPlanes != nil) } ?? true
            return isPlaced && isAlike && overlaps(written) ? remainder(outside: written) : [self]
        }

        private func remainder(outside written: Self) -> [Self] {
            var (core, rest) = (self, [Self]())
            func clip(_ held: Range<Int>?, to taken: Range<Int>?, _ set: (inout Self, Range<Int>) -> Void) {
                switch (held, taken) {
                case (let held?, let taken?):
                    let inner = held.clamped(to: taken)
                    rest += [held.lowerBound..<inner.lowerBound, inner.upperBound..<held.upperBound].filter { tail in !tail.isEmpty }.map { tail in
                        var piece = core
                        set(&piece, tail)
                        return piece
                    }
                    set(&core, inner)
                default: ()
                }
            }
            clip(bytes, to: written.bytes) { piece, range in piece.bytes = range }
            clip(subresources?.levels, to: written.subresources?.levels) { piece, range in piece.subresources?.levels = range }
            clip(subresources?.slices, to: written.subresources?.slices) { piece, range in piece.subresources?.slices = range }
            clip(subresources?.depthPlanes, to: written.subresources?.depthPlanes) { piece, range in piece.subresources?.depthPlanes = range }
            return rest
        }
    }

    static func regions(of allocation: any MTLAllocation, subresources: Subresources? = nil, bytes: Range<Int>? = nil) -> [Region] {
        [region(of: allocation, subresources: subresources, bytes: bytes)] + allocation.auxiliaryBuffers.map { region(of: $0) }
    }

    static func region(of allocation: any MTLAllocation, subresources: Subresources? = nil, bytes: Range<Int>? = nil) -> Region {
        let root = allocation.storageRoot
        let resource = root as? any MTLResource
        let texture = subresources ?? (allocation as? any MTLTexture).map(Subresources.init)
        let origin = texture?.texture ?? ObjectIdentifier(allocation)
        switch (root as? any MTLHeap ?? resource?.heap, resource) {
        case (let heap?, let resource?) where resource.storageMode != .memoryless:
            let storage = Self.heap(ObjectIdentifier(heap))
            switch heap.type {
            case .placement:
                let start = resource.heapOffset
                let placed = bytes.map { (start + $0.lowerBound)..<(start + $0.upperBound) } ?? (start..<(start + resource.allocatedSize))
                return Region(storage: storage, origin: origin, bytes: placed, subresources: texture)
            case .automatic: return Region(storage: storage, origin: origin, bytes: bytes, subresources: texture, automaticBacking: AutomaticAllocation(resource))
            default: return Region(storage: .allocation(ObjectIdentifier(root)), origin: origin, bytes: bytes, subresources: texture)
            }
        case (.some, nil): return Region(storage: .heap(ObjectIdentifier(root)), origin: origin)
        default:
            let surface = (root as? any MTLTexture).flatMap { texture in texture.iosurface.map { Self.surface(id: IOSurfaceGetID($0), plane: texture.iosurfacePlane) } }
            return Region(storage: surface ?? .allocation(ObjectIdentifier(root)), origin: origin, bytes: bytes, subresources: texture)
        }
    }

    package static func overlaps(_ first: any MTLAllocation, _ second: any MTLAllocation) -> Bool { overlaps(regions(of: first), regions(of: second)) }
    package static func overlaps(_ first: [any MTLAllocation], _ second: [any MTLAllocation]) -> Bool { overlaps(first.flatMap { regions(of: $0) }, second.flatMap { regions(of: $0) }) }

    static func overlaps(_ first: [Region], _ second: [Region]) -> Bool { first.contains { region in second.contains(where: region.overlaps) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLAllocation {
    var allocationBytes: Int {
        let surface = (self as? any MTLTexture)?.iosurface.map(IOSurfaceGetAllocSize) ?? 0
        return max(surface, allocatedSize)
    }

    var storageRoot: any MTLAllocation {
        switch self {
        case let texture as any MTLTexture: texture.parent?.storageRoot ?? texture.buffer ?? texture
        case let tensor as any MTLTensor: tensor.buffer ?? tensor
        default: self
        }
    }

    var residentAllocations: [any MTLAllocation] {
        switch self {
        case let texture as any MTLTexture where texture.storageMode == .memoryless: return []
        case let pipeline as any MTLComputePipelineState where !pipeline.supportIndirectCommandBuffers: return []
        case let pipeline as any MTLRenderPipelineState where !pipeline.supportIndirectCommandBuffers: return []
        case let tensor as any MTLTensor: return [tensor, tensor.storageRoot] + tensor.auxiliaryBuffers
        default:
            let root = storageRoot
            return switch (root as? any MTLTexture)?.placementHeap {
            case let heap?: [root, heap]
            case nil: [(root as? any MTLResource)?.heap ?? root]
            }
        }
    }

    var owningDevice: (any MTLDevice)? {
        switch self {
        case let resource as any MTLResource: resource.device
        case let heap as any MTLHeap: heap.device
        case let pipeline as any MTLComputePipelineState: pipeline.device
        case let pipeline as any MTLRenderPipelineState: pipeline.device
        case let pipeline as any MTL4MachineLearningPipelineState: pipeline.device
        default: nil
        }
    }

    fileprivate var auxiliaryBuffers: [any MTLBuffer] { (self as? any MTLTensor)?.auxiliaryPlanes.compactMap(\.buffer) ?? [] }
}

extension MTLTexture {
    package var residentByteCount: Int { max(allocatedSize, storageRoot.allocationBytes, placementHeap?.allocatedSize ?? 0) }

    package var sliceCount: Int { arrayLength * ([.typeCube, .typeCubeArray].contains(textureType) ? 6 : 1) }

    fileprivate var placementHeap: (any MTLHeap)? { isSparse == true ? VolumePages.of(self)?.heap ?? scheduling_placement_heap(self) : nil }

    package func canCopy(to target: any MTLTexture) -> Bool {
        device === target.device && allows([]) && target.allows([]) && width == target.width && height == target.height && depth == target.depth && pixelFormat == target.pixelFormat
            && textureType == target.textureType && sampleCount == target.sampleCount && arrayLength == target.arrayLength && mipmapLevelCount == target.mipmapLevelCount
            && !StorageIdentity.overlaps(self, target)
    }
}
