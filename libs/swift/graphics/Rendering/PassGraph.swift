internal import Encoding
internal import IOSurface
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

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

    struct Region: Hashable {
        let origin: ObjectIdentifier
        var bytes: Range<Int>?
        var subresources: Subresources?
        var automaticBacking: ObjectIdentifier?
        var isAliasable = false

        func overlaps(_ other: Self) -> Bool {
            switch (bytes, other.bytes, subresources, other.subresources) {
            case let (left?, right?, _, _) where !left.overlaps(right): false
            case let (_, _, left?, right?) where left.texture == right.texture:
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
            case .automatic: return (.heap(heapID), Region(origin: origin, subresources: texture, automaticBacking: rootID, isAliasable: resource.isAliasable()))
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
        source.contains { left, leftRegion in
            target.contains { right, rightRegion in
                switch (leftRegion.automaticBacking, rightRegion.automaticBacking) {
                case let (lhs?, rhs?) where lhs != rhs && !leftRegion.isAliasable && !rightRegion.isAliasable: false
                default: left == right && leftRegion.overlaps(rightRegion)
                }
            }
        }
    }
}

extension MTLAllocation {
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
}

extension MTLTexture {
    package func canCopy(to target: any MTLTexture) -> Bool {
        device === target.device && !isFramebufferOnly && !target.isFramebufferOnly && storageMode != .memoryless && target.storageMode != .memoryless && width == target.width
            && height == target.height && depth == target.depth && pixelFormat == target.pixelFormat && textureType == target.textureType && sampleCount == target.sampleCount
            && arrayLength == target.arrayLength && mipmapLevelCount == target.mipmapLevelCount && !StorageIdentity.overlaps(self, target)
    }
}

extension MTLIndirectCommandBuffer {
    fileprivate func validateExecution(_ range: Range<Int>, label: String) throws(MetalPipelineError) {
        switch (range.lowerBound, range.upperBound) {
        case (0...size, 0...size): ()
        default: throw .init(subject: label, reason: .invalidPassUsage("Indirect command range exceeds the buffer"))
        }
    }
}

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
}

public struct PassResourceUsage: Sendable {
    public let resource: any MTLAllocation
    public let access: ResourceAccess
    private let subresources: StorageIdentity.Subresources?
    private let bytes: Range<Int>?

    var storageRegions: [(StorageIdentity, StorageIdentity.Region)] { StorageIdentity.regions(of: resource, subresources: subresources, bytes: bytes) }

    package static func validateTextureBindings(_ usages: [Self], label: String) throws(MetalPipelineError) {
        let bindings = usages.enumerated()
        switch bindings.first(where: { index, target in
            target.resource is any MTLTexture && !target.access.writeStages.isEmpty
                && bindings.contains { other, usage in other != index && StorageIdentity.overlaps(target.storageRegions, usage.storageRegions) }
        }) {
        case .some: throw .init(subject: label, reason: .invalidPassUsage("A writable texture overlaps another shader argument"))
        case nil: ()
        }
    }

    public init(resource: any MTLAllocation, access: ResourceAccess) {
        self.resource = resource
        self.access = access
        subresources = nil
        bytes = nil
    }

    fileprivate init(buffer: any MTLBuffer, bytes: Range<Int>, access: ResourceAccess) {
        resource = buffer
        self.access = access
        subresources = nil
        self.bytes = bytes
    }

    init(buffer: any MTLBuffer, offset: Int, length: Int, access: ResourceAccess, label: String, alignment: Int = 1) throws(MetalPipelineError) {
        switch (offset, length) {
        case (0...buffer.length, 0...) where length <= buffer.length - offset && (buffer.gpuAddress + UInt64(offset)).isMultiple(of: UInt64(alignment)) && length.isMultiple(of: alignment):
            self.init(buffer: buffer, bytes: offset..<(offset + length), access: access)
        default: throw .init(subject: label, reason: .invalidPassUsage("Buffer range is out of bounds or misaligned"))
        }
    }

    fileprivate init(attachment texture: any MTLTexture, access: ResourceAccess, level: Int, slice: Int, depthPlane: Int, layers: Int, label: String) throws(MetalPipelineError) {
        var region = StorageIdentity.Subresources(texture)
        try PassGraph.require(
            (0..<region.levels.count).contains(level) && (texture.usage == .unknown || texture.usage.contains(.renderTarget)), subject: label,
            message: "Render attachment has incompatible mip level or usage")
        let mip = region.levels.lowerBound + level
        region.levels = mip..<(mip + 1)
        switch texture.textureType {
        case .type3D:
            let depth = max(1, texture.depth >> level)
            try PassGraph.require(slice == 0 && (0..<depth).contains(depthPlane) && layers <= depth - depthPlane, subject: label, message: "Render attachment depth planes exceed the mip depth")
            region.depthPlanes = depthPlane..<(depthPlane + layers)
        default:
            try PassGraph.require((0..<region.slices.count).contains(slice) && layers <= region.slices.count - slice, subject: label, message: "Render attachment slices exceed the texture")
            let baseSlice = region.slices.lowerBound + slice
            region.slices = baseSlice..<(baseSlice + layers)
        }
        subresources = region
        resource = texture
        self.access = access
        bytes = nil
    }
}

struct RenderAttachments: Sendable {
    let colorFormats: [MTLPixelFormat]
    let sampleCount: Int
    let usages: [PassResourceUsage]

    init(_ descriptor: MTL4RenderPassDescriptor, device: any MTLDevice, label: String, stages: MTLStages = .fragment) throws(MetalPipelineError) {
        switch stages {
        case .fragment, .tile, [.fragment, .tile]: ()
        default: throw .init(subject: label, reason: .invalidPassUsage("Attachment access requires fragment or tile stages"))
        }
        let colors: [MTLRenderPassAttachmentDescriptor?] = (0..<maximumColorAttachmentCount).map { descriptor.colorAttachments[$0] }
        let formats = colors.map { $0?.texture?.pixelFormat ?? .invalid }
        colorFormats = formats.lastIndex { $0 != .invalid }.map { Array(formats[...$0]) } ?? []
        let attachments = (colors + [descriptor.depthAttachment, descriptor.stencilAttachment]).compactMap(\.self)
        let targets = attachments.compactMap(\.texture)
        let samples = targets.first?.sampleCount ?? descriptor.defaultRasterSampleCount
        try PassGraph.require(
            samples > 0 && device.supportsTextureSampleCount(samples) && targets.allSatisfy { $0.device === device && $0.sampleCount == samples }, subject: label,
            message: "Render attachments require matching sample counts on the rendering device")
        sampleCount = samples
        let layers = max(1, descriptor.renderTargetArrayLength)
        let outputs = try attachments.map { attachment throws(MetalPipelineError) -> [PassResourceUsage] in
            switch attachment.texture {
            case nil:
                switch attachment.storeAction {
                case .multisampleResolve, .storeAndMultisampleResolve: throw .init(subject: label, reason: .invalidPassUsage("Multisample resolve requires a source attachment"))
                default: return []
                }
            case let source?:
                let access: ResourceAccess = attachment.loadAction == .load ? .readWrite(stages: stages) : .write(stages: stages)
                let sourceUse = try PassResourceUsage(
                    attachment: source, access: access, level: attachment.level, slice: attachment.slice, depthPlane: attachment.depthPlane, layers: layers, label: label)
                let width = max(1, source.width >> attachment.level)
                let height = max(1, source.height >> attachment.level)
                try PassGraph.require(
                    (0...width).contains(descriptor.renderTargetWidth) && (0...height).contains(descriptor.renderTargetHeight), subject: label,
                    message: "The render area exceeds an attachment's mip extent")
                try PassGraph.require(
                    source.storageMode != .memoryless || (attachment.loadAction != .load && (attachment.storeAction == .dontCare || attachment.storeAction == .multisampleResolve)), subject: label,
                    message: "A memoryless attachment cannot load or store its contents")
                switch (attachment.storeAction, attachment.resolveTexture) {
                case (.multisampleResolve, let target?), (.storeAndMultisampleResolve, let target?):
                    let targetUse = try PassResourceUsage(
                        attachment: target, access: .write(stages: stages), level: attachment.resolveLevel, slice: attachment.resolveSlice, depthPlane: attachment.resolveDepthPlane, layers: layers,
                        label: label)
                    try PassGraph.require(
                        samples > 1 && target.sampleCount == 1 && target.device === device && target.pixelFormat == source.pixelFormat && target.storageMode != .memoryless
                            && max(1, target.width >> attachment.resolveLevel) == width && max(1, target.height >> attachment.resolveLevel) == height, subject: label,
                        message: "Invalid multisample resolve attachment")
                    try PassGraph.require(!StorageIdentity.overlaps(sourceUse.storageRegions, targetUse.storageRegions), subject: label, message: "Resolve source and target overlap")
                    return [sourceUse, targetUse]
                case (.multisampleResolve, nil), (.storeAndMultisampleResolve, nil): throw .init(subject: label, reason: .invalidPassUsage("Multisample resolve requires a destination attachment"))
                case (.unknown, _): throw .init(subject: label, reason: .invalidPassUsage("Render attachments require a store action at encoder creation"))
                default: return [sourceUse]
                }
            }
        }
        let visibility = descriptor.visibilityResultBuffer.map { buffer in
            let access: ResourceAccess = descriptor.visibilityResultType == .accumulate ? .readWrite(stages: .fragment) : .write(stages: .fragment)
            return PassResourceUsage(resource: buffer, access: access)
        }
        usages = outputs.flatMap(\.self) + [visibility].compactMap(\.self)
    }
}

public struct QueueEventWait: Sendable {
    public let event: any MTLSharedEvent
    public let value: UInt64
    public let timeout: Duration

    public init(event: any MTLSharedEvent, value: UInt64, timeout: Duration = .seconds(4)) {
        self.event = event
        self.value = value
        self.timeout = timeout
    }

    var isSatisfied: Bool { event.signaledValue >= value }
}

public struct QueueEventSignal: Sendable {
    public let event: any MTLSharedEvent
    public let value: UInt64

    public init(event: any MTLSharedEvent, value: UInt64) {
        self.event = event
        self.value = value
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public struct FencePool: ~Copyable, Sendable {
    private let device: any MTLDevice
    private var pooled: [any MTLFence] = []
    private var nextIndex = 0

    public init(device: any MTLDevice) { self.device = device }

    public mutating func reset() { nextIndex = 0 }

    public mutating func acquire() throws(MetalPipelineError) -> any MTLFence {
        switch nextIndex {
        case pooled.count:
            switch device.makeFence() {
            case let fence?: pooled.append(fence)
            case nil: throw .init(subject: "FencePool", reason: .resourceCreationFailed("MTLFence"))
            }
        default: ()
        }
        let fence = pooled[nextIndex]
        nextIndex += 1
        return fence
    }
}

struct BarrierTracker {
    fileprivate static var renderStages: MTLStages { [.vertex, .fragment, .tile, .object, .mesh] }
    fileprivate static var computeStages: MTLStages { [.dispatch, .blit, .accelerationStructure] }

    fileprivate static func validate(_ usages: [PassResourceUsage], stages: MTLStages, label: String) throws(MetalPipelineError) {
        try PassGraph.require(
            usages.allSatisfy { stages.isSuperset(of: $0.access.readStages.union($0.access.writeStages)) }, subject: label, message: "Resource access stages do not belong to this encoder")
    }

    enum Source {
        case encoder
        case metalFX(any MTLFence)
    }

    struct Access {
        let reads: MTLStages
        let writes: MTLStages

        var stages: MTLStages { reads.union(writes) }

        func union(_ access: Self) -> Self { Self(reads: reads.union(access.reads), writes: writes.union(access.writes)) }
    }

    struct Accesses {
        private(set) var storage: [StorageIdentity: [StorageIdentity.Region: Access]]

        private init(storage: [StorageIdentity: [StorageIdentity.Region: Access]]) { self.storage = storage }

        init(_ usages: [PassResourceUsage], effect: ObjectIdentifier? = nil) {
            let effects = effect.map { [StorageIdentity.metalFX($0): [StorageIdentity.Region(origin: $0): Access(reads: .dispatch, writes: .dispatch)]] } ?? [:]
            storage = usages.reduce(into: effects) { storage, usage in
                let access = Access(reads: usage.access.readStages, writes: usage.access.writeStages)
                usage.storageRegions.forEach { backing, region in storage[backing, default: [:]][region] = storage[backing]?[region].map { $0.union(access) } ?? access }
            }
        }

        mutating func include(_ incoming: Self) -> Self {
            let uncovered = incoming.storage.reduce(into: [StorageIdentity: [StorageIdentity.Region: Access]]()) { missing, entry in
                entry.value.forEach { region, access in
                    switch storage[entry.key]?[region] {
                    case let known?:
                        let new = Access(reads: access.reads.subtracting(known.stages), writes: access.writes.subtracting(known.writes))
                        switch new.stages {
                        case []: ()
                        default:
                            missing[entry.key, default: [:]][region] = new
                            storage[entry.key, default: [:]][region] = known.union(access)
                        }
                    case nil:
                        storage[entry.key, default: [:]][region] = access
                        missing[entry.key, default: [:]][region] = access
                    }
                }
            }
            return Self(storage: uncovered)
        }
    }

    struct Dependencies {
        enum Boundary {
            case encoder
            case queue
        }

        struct Barrier: Hashable {
            let before: MTLStages
            let visibility: MTL4VisibilityOptions

            func hash(into hasher: inout Hasher) {
                hasher.combine(before.rawValue)
                hasher.combine(visibility.rawValue)
            }
        }

        struct FenceWait {
            let fence: any MTLFence
            var stages: MTLStages = []
            var aliasStages: MTLStages = []
        }

        private(set) var barriers: [Barrier: MTLStages] = [:]
        private(set) var fences: [ObjectIdentifier: FenceWait] = [:]

        mutating func include(_ source: Source, after: MTLStages, before: MTLStages, visibility: MTL4VisibilityOptions) {
            switch (source, before.isEmpty, after.isEmpty) {
            case (.encoder, false, false): barriers[Barrier(before: before, visibility: visibility), default: []].formUnion(after)
            case (.metalFX(let fence), false, _):
                let keyPath: WritableKeyPath<FenceWait, MTLStages> = visibility.contains(.resourceAlias) ? \.aliasStages : \.stages
                fences[ObjectIdentifier(fence), default: FenceWait(fence: fence)][keyPath: keyPath].formUnion(before)
            default: ()
            }
        }

        func encodeBarriers(in encoder: any MTL4CommandEncoder, at boundary: Boundary) {
            barriers.forEach { barrier, after in
                let aliases = barriers[Barrier(before: barrier.before, visibility: .resourceAlias)] ?? []
                let device = barriers[Barrier(before: barrier.before, visibility: .device)] ?? []
                let uncovered =
                    switch barrier.visibility {
                    case .resourceAlias: after
                    case .device: after.subtracting(aliases)
                    default: after.subtracting(device.union(aliases))
                    }
                switch (boundary, uncovered.isEmpty) {
                case (_, true): ()
                case (.encoder, false): encoder.barrier(afterEncoderStages: uncovered, beforeEncoderStages: barrier.before, visibilityOptions: barrier.visibility)
                case (.queue, false): encoder.barrier(afterQueueStages: uncovered, beforeStages: barrier.before, visibilityOptions: barrier.visibility)
                }
            }
        }

        func encodeFenceWaits(in encoder: any MTL4CommandEncoder, residency: inout RecordingResidency, aliasStage: MTLStages? = nil) {
            var aliasStages: MTLStages = []
            fences.values.forEach { wait in
                let stages = wait.stages.subtracting(wait.aliasStages)
                let before: MTLStages =
                    switch (wait.aliasStages, aliasStage) {
                    case ([], _), (_, nil): stages
                    case (_, let stage?): stage.union(stages)
                    }
                switch before {
                case []: ()
                default:
                    residency.retain(fence: wait.fence)
                    encoder.waitForFence(wait.fence, beforeEncoderStages: before)
                    aliasStages.formUnion(wait.aliasStages)
                }
            }
            switch (aliasStage, aliasStages) {
            case (_, []), (nil, _): ()
            case (let stage?, let stages): encoder.barrier(afterEncoderStages: stage, beforeEncoderStages: stages, visibilityOptions: .resourceAlias)
            }
        }
    }

    private struct History {
        var write: (source: Source, stages: MTLStages, ticket: UInt64)?
        var encoderReads: [UInt64: MTLStages] = [:]
        var metalFXReads: [ObjectIdentifier: (fence: any MTLFence, ticket: UInt64)] = [:]

        func pending(after completed: UInt64) -> Self? {
            let pending = Self(
                write: write.flatMap { $0.ticket > completed ? $0 : nil }, encoderReads: encoderReads.filter { ticket, _ in ticket > completed },
                metalFXReads: metalFXReads.filter { _, access in access.ticket > completed })
            return pending.write == nil && pending.encoderReads.isEmpty && pending.metalFXReads.isEmpty ? nil : pending
        }

        mutating func record(_ access: Access, from source: Source, ticket: UInt64) {
            write = access.writes.isEmpty ? write : (source, access.writes, ticket)
            let reads = access.reads.subtracting(access.writes)
            switch (source, reads.isEmpty) {
            case (.encoder, false): encoderReads[ticket, default: []].formUnion(reads)
            case (.metalFX(let fence), false): metalFXReads[ObjectIdentifier(fence)] = (fence, ticket)
            default: ()
            }
        }
    }

    private var history: [StorageIdentity: [StorageIdentity.Region: History]] = [:]
    private var ticket: UInt64 = 0
    private var completedThrough: UInt64 = 0

    mutating func beginSubmission(completedThrough completed: UInt64) {
        ticket += 1
        switch completed {
        case let completed where completed > completedThrough:
            completedThrough = completed
            history = history.compactMapValues { regions in
                let pending = regions.compactMapValues { $0.pending(after: completed) }
                return pending.isEmpty ? nil : pending
            }
        default: ()
        }
    }

    mutating func discardHistory() { history.removeAll(keepingCapacity: true) }

    func dependencies(for accesses: Accesses) -> Dependencies {
        accesses.storage.reduce(into: Dependencies()) { dependencies, storage in
            history[storage.key]?.forEach { prior, previous in
                storage.value.lazy.filter { prior.overlaps($0.key) }.forEach { region, access in
                    let aliases = prior.origin != region.origin
                    previous.write.map { write in dependencies.include(write.source, after: write.stages, before: access.stages, visibility: aliases ? .resourceAlias : .device) }
                    switch access.writes {
                    case []: ()
                    case let writes:
                        let visibility: MTL4VisibilityOptions = aliases ? .resourceAlias : []
                        let readers = previous.encoderReads.values.reduce(MTLStages()) { stages, reader in stages.union(reader) }
                        dependencies.include(.encoder, after: readers, before: writes, visibility: visibility)
                        previous.metalFXReads.values.forEach { dependencies.include(.metalFX($0.fence), after: [], before: writes, visibility: visibility) }
                    }
                }
            }
        }
    }

    mutating func record(_ accesses: Accesses, source: Source) {
        accesses.storage.forEach { backing, regions in
            regions.forEach { region, access in
                switch access.writes {
                case []: ()
                default: history[backing, default: [:]][region] = History()
                }
                history[backing, default: [:]][region, default: History()].record(access, from: source, ticket: ticket)
            }
        }
    }

    fileprivate func prepareCommand(
        _ usages: [PassResourceUsage], in encoder: any MTL4CommandEncoder, following queue: Self, accessed: inout Accesses, residency: inout RecordingResidency
    ) throws(MetalPipelineError) -> Accesses {
        let subject = encoder.label ?? "PassGraph"
        let device = encoder.commandBuffer?.device
        switch usages.first(where: { $0.resource.owningDevice.map { $0 !== device } ?? false }) {
        case .some: throw .init(subject: subject, reason: .invalidPassUsage("Command resources belong to another Metal device"))
        case nil: ()
        }
        let accesses = Accesses(usages)
        let local = dependencies(for: accesses)
        let (supported, aliasStage): (MTLStages, MTLStages)
        switch encoder as? any MTL4RenderCommandEncoder {
        case .some:
            switch local.barriers.values.first(where: { !$0.isDisjoint(with: [.fragment, .tile]) }) {
            case .some: throw .init(subject: subject, reason: .invalidPassUsage("Dependent fragment or tile commands require separate render passes"))
            case nil: (supported, aliasStage) = (Self.renderStages, .vertex)
            }
        case nil: (supported, aliasStage) = (Self.computeStages, .dispatch)
        }
        try Self.validate(usages, stages: supported, label: subject)
        let prior = queue.dependencies(for: accessed.include(accesses))
        prior.encodeBarriers(in: encoder, at: .queue)
        prior.encodeFenceWaits(in: encoder, residency: &residency, aliasStage: aliasStage)
        local.encodeBarriers(in: encoder, at: .encoder)
        usages.forEach { residency.retain($0.resource) }
        return accesses
    }
}

private protocol RecordingScope: ~Copyable {
    var accesses: BarrierTracker.Accesses { get }
    var recordingFailure: MetalPipelineError? { get }
    var residency: RecordingResidency { get set }
}

extension RecordingScope where Self: ~Copyable { fileprivate var recordingFailure: MetalPipelineError? { nil } }

public struct RenderPassScope: ~Copyable, ~Sendable, RecordingScope {
    // --- [STATE]

    public let encoder: any MTL4RenderCommandEncoder
    fileprivate var residency: RecordingResidency
    private let queue: BarrierTracker
    private let attachments: [(StorageIdentity, StorageIdentity.Region)]
    private var commands = BarrierTracker()
    fileprivate private(set) var accesses: BarrierTracker.Accesses
    private var boundPipeline: ObjectIdentifier?
    private var boundDepthStencil: ObjectIdentifier?
    private var boundCullMode: MTLCullMode?
    private var boundWinding: MTLWinding?
    private var boundTriangleFillMode: MTLTriangleFillMode?
    private var boundDepthBias: (bias: Float, slope: Float, clamp: Float)?
    private var boundStencilReference: (front: UInt32, back: UInt32)?

    fileprivate init(
        encoder: any MTL4RenderCommandEncoder, residency: consuming RecordingResidency, queue: BarrierTracker, accesses: BarrierTracker.Accesses,
        attachments: [(StorageIdentity, StorageIdentity.Region)]
    ) {
        self.encoder = encoder
        self.residency = residency
        self.queue = queue
        self.accesses = accesses
        self.attachments = attachments
    }

    // --- [CONFIGURATION]

    public mutating func setRenderPipelineState(_ pipelineState: any MTLRenderPipelineState) {
        let identifier = ObjectIdentifier(pipelineState)
        switch boundPipeline {
        case .some(identifier): ()
        default:
            boundPipeline = identifier
            residency.retain(renderPipeline: pipelineState)
            encoder.setRenderPipelineState(pipelineState)
        }
    }

    public mutating func setDepthStencilState(_ state: (any MTLDepthStencilState)?) {
        let identifier = state.map { ObjectIdentifier($0) }
        switch (boundDepthStencil, identifier) {
        case (nil, nil): ()
        case (let current?, let next?) where current == next: ()
        default:
            boundDepthStencil = identifier
            _ = state.map { residency.retain(depthStencilState: $0) }
            encoder.setDepthStencilState(state)
        }
    }

    public mutating func setCullMode(_ cullMode: MTLCullMode) {
        switch boundCullMode {
        case .some(cullMode): ()
        default:
            boundCullMode = cullMode
            encoder.setCullMode(cullMode)
        }
    }

    public mutating func setFrontFacing(_ winding: MTLWinding) {
        switch boundWinding {
        case .some(winding): ()
        default:
            boundWinding = winding
            encoder.setFrontFacing(winding)
        }
    }

    public mutating func setTriangleFillMode(_ fillMode: MTLTriangleFillMode) {
        switch boundTriangleFillMode {
        case .some(fillMode): ()
        default:
            boundTriangleFillMode = fillMode
            encoder.setTriangleFillMode(fillMode)
        }
    }

    public mutating func setDepthBias(_ bias: Float, slopeScale: Float, clamp: Float) {
        let next = (bias, slopeScale, clamp)
        switch boundDepthBias {
        case let current? where current == next: ()
        default:
            boundDepthBias = next
            encoder.setDepthBias(bias, slopeScale: slopeScale, clamp: clamp)
        }
    }

    public mutating func setStencilReferenceValue(front: UInt32, back: UInt32) {
        let next = (front, back)
        switch boundStencilReference {
        case let current? where current == next: ()
        default:
            boundStencilReference = next
            encoder.setStencilReferenceValue(front: front, back: back)
        }
    }

    public func setViewport(_ viewport: MTLViewport) { encoder.setViewport(viewport) }

    public func setScissorRect(_ rect: MTLScissorRect) { encoder.setScissorRect(rect) }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?, atStages stages: MTLRenderStages) {
        _ = table.map { residency.retain(table: $0) }
        encoder.setArgumentTable(table, stages: stages)
    }

    // --- [DRAW_AND_BARRIERS]

    public func drawPrimitives(primitiveType: MTLPrimitiveType, vertexStart: Int, vertexCount: Int, instanceCount: Int = 1, baseInstance: Int = 0) {
        encoder.drawPrimitives(primitiveType: primitiveType, vertexStart: vertexStart, vertexCount: vertexCount, instanceCount: instanceCount, baseInstance: baseInstance)
    }

    public mutating func drawPrimitives(primitiveType: MTLPrimitiveType, indirectBuffer: any MTLBuffer, indirectOffset: Int = 0, usages: [PassResourceUsage] = []) throws(MetalPipelineError) {
        let arguments = try PassResourceUsage(
            buffer: indirectBuffer, offset: indirectOffset, length: MemoryLayout<MTLDrawPrimitivesIndirectArguments>.size, access: .read(stages: .vertex), label: encoder.label ?? "RenderPass",
            alignment: MemoryLayout<MTLDrawPrimitivesIndirectArguments>.alignment)
        try prepareDraw([arguments] + usages)
        encoder.drawPrimitives(primitiveType: primitiveType, indirectBuffer: indirectBuffer.gpuAddress + UInt64(indirectOffset))
    }

    public mutating func drawIndexedPrimitives(
        primitiveType: MTLPrimitiveType, indexType: MTLIndexType, indexBuffer: any MTLBuffer, indices: Range<Int>, instanceCount: Int = 1, baseVertex: Int = 0, baseInstance: Int = 0,
        usages: [PassResourceUsage] = []
    ) throws(MetalPipelineError) {
        let bytes = try indexBytes(indices, in: indexBuffer, type: indexType)
        try prepareDraw([PassResourceUsage(buffer: indexBuffer, bytes: bytes, access: .read(stages: .vertex))] + usages)
        encoder.drawIndexedPrimitives(
            primitiveType: primitiveType, indexCount: indices.count, indexType: indexType, indexBuffer: indexBuffer.gpuAddress + UInt64(bytes.lowerBound), indexBufferLength: bytes.count,
            instanceCount: instanceCount, baseVertex: baseVertex, baseInstance: baseInstance)
    }

    public mutating func drawIndexedPrimitives(
        primitiveType: MTLPrimitiveType, indexType: MTLIndexType, indexBuffer: any MTLBuffer, indices: Range<Int>, indirectBuffer: any MTLBuffer, indirectOffset: Int = 0,
        usages: [PassResourceUsage] = []
    ) throws(MetalPipelineError) {
        let bytes = try indexBytes(indices, in: indexBuffer, type: indexType)
        let arguments = try PassResourceUsage(
            buffer: indirectBuffer, offset: indirectOffset, length: MemoryLayout<MTLDrawIndexedPrimitivesIndirectArguments>.size, access: .read(stages: .vertex), label: encoder.label ?? "RenderPass",
            alignment: MemoryLayout<MTLDrawIndexedPrimitivesIndirectArguments>.alignment)
        try prepareDraw([PassResourceUsage(buffer: indexBuffer, bytes: bytes, access: .read(stages: .vertex)), arguments] + usages)
        encoder.drawIndexedPrimitives(
            primitiveType: primitiveType, indexType: indexType, indexBuffer: indexBuffer.gpuAddress + UInt64(bytes.lowerBound), indexBufferLength: bytes.count,
            indirectBuffer: indirectBuffer.gpuAddress + UInt64(indirectOffset))
    }

    /// Declare the resources used by the commands, including pipelines stored in the indirect buffer.
    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>, usages: [PassResourceUsage]) throws(MetalPipelineError) {
        try buffer.validateExecution(range, label: encoder.label ?? "RenderPass")
        try prepareDraw([PassResourceUsage(resource: buffer, access: .read(stages: [.vertex, .object, .mesh]))] + usages)
        encoder.executeCommands(buffer: buffer, range: range)
    }

    /// Executes a GPU-produced range. The producer must keep that range within the command buffer.
    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, rangeBuffer: any MTLBuffer, usages: [PassResourceUsage], rangeOffset: Int = 0) throws(MetalPipelineError) {
        let stages: MTLStages = [.vertex, .object, .mesh]
        let range = try PassResourceUsage(
            buffer: rangeBuffer, offset: rangeOffset, length: MemoryLayout<MTLIndirectCommandBufferExecutionRange>.size, access: .read(stages: stages), label: encoder.label ?? "RenderPass",
            alignment: MemoryLayout<MTLIndirectCommandBufferExecutionRange>.alignment)
        try prepareDraw([PassResourceUsage(resource: buffer, access: .read(stages: stages)), range] + usages)
        encoder.executeCommands(buffer: buffer, indirectBuffer: rangeBuffer.gpuAddress + UInt64(rangeOffset))
    }

    private func indexBytes(_ indices: Range<Int>, in buffer: any MTLBuffer, type: MTLIndexType) throws(MetalPipelineError) -> Range<Int> {
        let subject = encoder.label ?? "RenderPass"
        let stride =
            switch type {
            case .uint16: MemoryLayout<UInt16>.stride
            case .uint32: MemoryLayout<UInt32>.stride
            @unknown default: throw .init(subject: subject, reason: .invalidPassUsage("Unsupported index type"))
            }
        return switch indices.lowerBound {
        case 0... where indices.upperBound <= buffer.length / stride && buffer.gpuAddress.isMultiple(of: UInt64(stride)): (indices.lowerBound * stride)..<(indices.upperBound * stride)
        default: throw .init(subject: subject, reason: .invalidPassUsage("Index range is out of bounds or misaligned"))
        }
    }

    package mutating func prepareDraw(_ usages: [PassResourceUsage]) throws(MetalPipelineError) {
        switch usages.first(where: { StorageIdentity.overlaps($0.storageRegions, attachments) }) {
        case .some: throw .init(subject: encoder.label ?? "RenderPass", reason: .invalidPassUsage("Draw resources overlap a render attachment"))
        case nil:
            let access = try commands.prepareCommand(usages, in: encoder, following: queue, accessed: &accesses, residency: &residency)
            commands.record(access, source: .encoder)
        }
    }

    public func barrier(afterEncoderStages: MTLStages, beforeEncoderStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) throws(MetalPipelineError) {
        switch afterEncoderStages.intersection([.fragment, .tile]) {
        case []: encoder.barrier(afterEncoderStages: afterEncoderStages, beforeEncoderStages: beforeEncoderStages, visibilityOptions: visibilityOptions)
        default: throw .init(subject: "RenderPassScope", reason: .invalidPassUsage("TBDR forbids .fragment or .tile in afterEncoderStages"))
        }
    }

    public func barrier(afterQueueStages: MTLStages, beforeStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) {
        encoder.barrier(afterQueueStages: afterQueueStages, beforeStages: beforeStages, visibilityOptions: visibilityOptions)
    }

    public func barrier(afterStages: MTLStages, beforeQueueStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) {
        encoder.barrier(afterStages: afterStages, beforeQueueStages: beforeQueueStages, visibilityOptions: visibilityOptions)
    }

    public mutating func updateFence(_ fence: any MTLFence, afterEncoderStages: MTLStages) {
        residency.retain(fence: fence)
        encoder.updateFence(fence, afterEncoderStages: afterEncoderStages)
    }

    public mutating func waitForFence(_ fence: any MTLFence, beforeEncoderStages: MTLStages) {
        residency.retain(fence: fence)
        encoder.waitForFence(fence, beforeEncoderStages: beforeEncoderStages)
    }

    public mutating func writeTimestamp(after stage: MTLRenderStages, counterHeap: any MTL4CounterHeap, index: Int, granularity: MTL4TimestampGranularity = .precise) {
        residency.retain(counterHeap: counterHeap)
        encoder.writeTimestamp(granularity: granularity, after: stage, counterHeap: counterHeap, index: index)
    }
}

public struct ComputePassScope: ~Copyable, ~Sendable, RecordingScope {
    // --- [STATE]

    public let encoder: any MTL4ComputeCommandEncoder
    fileprivate var residency: RecordingResidency
    private let queue: BarrierTracker
    private var boundPipeline: ObjectIdentifier?
    private var commands = BarrierTracker()
    fileprivate private(set) var accesses: BarrierTracker.Accesses
    fileprivate private(set) var recordingFailure: MetalPipelineError?

    init(encoder: any MTL4ComputeCommandEncoder, residency: consuming RecordingResidency, queue: BarrierTracker, accesses: BarrierTracker.Accesses) {
        self.encoder = encoder
        self.residency = residency
        self.queue = queue
        self.accesses = accesses
    }

    // --- [DISPATCH_AND_BLIT]

    package mutating func encode(accessing usages: [PassResourceUsage], _ command: (inout Self) -> Void) {
        do throws(MetalPipelineError) {
            let access = try commands.prepareCommand(usages, in: encoder, following: queue, accessed: &accesses, residency: &residency)
            command(&self)
            commands.record(access, source: .encoder)
        } catch { recordingFailure = recordingFailure ?? error }
    }

    public mutating func setComputePipelineState(_ pipelineState: any MTLComputePipelineState) {
        let identifier = ObjectIdentifier(pipelineState)
        switch boundPipeline {
        case .some(identifier): ()
        default:
            boundPipeline = identifier
            residency.retain(computePipeline: pipelineState)
            encoder.setComputePipelineState(pipelineState)
        }
    }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?) {
        _ = table.map { residency.retain(table: $0) }
        encoder.setArgumentTable(table)
    }

    public func setThreadgroupMemoryLength(_ length: Int, atIndex index: Int) { encoder.setThreadgroupMemoryLength(length, index: index) }

    public func setImageblockWidth(_ width: Int, height: Int) { encoder.setImageblockSize(width: width, height: height) }

    public func dispatchThreads(_ threadsPerGrid: MTLSize, threadsPerThreadgroup: MTLSize) { encoder.dispatchThreads(threadsPerGrid: threadsPerGrid, threadsPerThreadgroup: threadsPerThreadgroup) }

    public func dispatchThreadgroups(_ threadgroupsPerGrid: MTLSize, threadsPerThreadgroup: MTLSize) {
        encoder.dispatchThreadgroups(threadgroupsPerGrid: threadgroupsPerGrid, threadsPerThreadgroup: threadsPerThreadgroup)
    }

    public mutating func copy(from sourceBuffer: any MTLBuffer, sourceOffset: Int, to destinationBuffer: any MTLBuffer, destinationOffset: Int, size: Int) {
        let subject = encoder.label ?? "ComputePass"
        do throws(MetalPipelineError) {
            let source = try PassResourceUsage(buffer: sourceBuffer, offset: sourceOffset, length: size, access: .read(stages: .blit), label: subject)
            let target = try PassResourceUsage(buffer: destinationBuffer, offset: destinationOffset, length: size, access: .write(stages: .blit), label: subject)
            switch size {
            case 0: ()
            case _ where StorageIdentity.overlaps(source.storageRegions, target.storageRegions): throw .init(subject: subject, reason: .invalidPassUsage("Copy source and destination overlap"))
            default:
                encode(accessing: [source, target]) { scope in
                    scope.encoder.copy(sourceBuffer: sourceBuffer, sourceOffset: sourceOffset, destinationBuffer: destinationBuffer, destinationOffset: destinationOffset, size: size)
                }
            }
        } catch { recordingFailure = recordingFailure ?? error }
    }

    public mutating func copy(from sourceTexture: any MTLTexture, to destinationTexture: any MTLTexture) {
        switch sourceTexture {
        case let source where source.canCopy(to: destinationTexture):
            let usages = [PassResourceUsage(resource: source, access: .read(stages: .blit)), PassResourceUsage(resource: destinationTexture, access: .write(stages: .blit))]
            encode(accessing: usages) { $0.encoder.copy(sourceTexture: source, destinationTexture: destinationTexture) }
        default: recordingFailure = recordingFailure ?? .init(subject: encoder.label ?? "ComputePass", reason: .invalidPassUsage("Incompatible or overlapping texture copy operands"))
        }
    }

    public mutating func fill(buffer: any MTLBuffer, range: Range<Int>, value: UInt8) {
        switch (range.lowerBound, range.upperBound) {
        case (0...buffer.length, 0...buffer.length) where range.isEmpty: ()
        case (0...buffer.length, 0...buffer.length):
            encode(accessing: [PassResourceUsage(buffer: buffer, bytes: range, access: .write(stages: .blit))]) { $0.encoder.fill(buffer: buffer, range: range, value: value) }
        default: recordingFailure = recordingFailure ?? .init(subject: encoder.label ?? "ComputePass", reason: .invalidPassUsage("Fill range exceeds the buffer"))
        }
    }

    /// Declare the resources used by the commands, including pipelines stored in the indirect buffer.
    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, range: Range<Int>, usages: [PassResourceUsage]) throws(MetalPipelineError) {
        try buffer.validateExecution(range, label: encoder.label ?? "ComputePass")
        let access = try commands.prepareCommand(
            [PassResourceUsage(resource: buffer, access: .read(stages: .dispatch))] + usages, in: encoder, following: queue, accessed: &accesses, residency: &residency)
        encoder.executeCommands(buffer: buffer, range: range)
        commands.record(access, source: .encoder)
    }

    /// Executes a GPU-produced range. The producer must keep that range within the command buffer.
    public mutating func executeCommands(buffer: any MTLIndirectCommandBuffer, rangeBuffer: any MTLBuffer, usages: [PassResourceUsage], rangeOffset: Int = 0) throws(MetalPipelineError) {
        let range = try PassResourceUsage(
            buffer: rangeBuffer, offset: rangeOffset, length: MemoryLayout<MTLIndirectCommandBufferExecutionRange>.size, access: .read(stages: .dispatch), label: encoder.label ?? "ComputePass",
            alignment: MemoryLayout<MTLIndirectCommandBufferExecutionRange>.alignment)
        let access = try commands.prepareCommand(
            [PassResourceUsage(resource: buffer, access: .read(stages: .dispatch)), range] + usages, in: encoder, following: queue, accessed: &accesses, residency: &residency)
        encoder.executeCommands(buffer: buffer, indirectBuffer: rangeBuffer.gpuAddress + UInt64(rangeOffset))
        commands.record(access, source: .encoder)
    }

    public func barrier(afterEncoderStages: MTLStages, beforeEncoderStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) {
        encoder.barrier(afterEncoderStages: afterEncoderStages, beforeEncoderStages: beforeEncoderStages, visibilityOptions: visibilityOptions)
    }

    public func barrier(afterQueueStages: MTLStages, beforeStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) {
        encoder.barrier(afterQueueStages: afterQueueStages, beforeStages: beforeStages, visibilityOptions: visibilityOptions)
    }

    public func barrier(afterStages: MTLStages, beforeQueueStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) {
        encoder.barrier(afterStages: afterStages, beforeQueueStages: beforeQueueStages, visibilityOptions: visibilityOptions)
    }

    public mutating func updateFence(_ fence: any MTLFence, afterEncoderStages: MTLStages) {
        residency.retain(fence: fence)
        encoder.updateFence(fence, afterEncoderStages: afterEncoderStages)
    }

    public mutating func waitForFence(_ fence: any MTLFence, beforeEncoderStages: MTLStages) {
        residency.retain(fence: fence)
        encoder.waitForFence(fence, beforeEncoderStages: beforeEncoderStages)
    }

    public mutating func writeTimestamp(counterHeap: any MTL4CounterHeap, index: Int, granularity: MTL4TimestampGranularity = .precise) {
        residency.retain(counterHeap: counterHeap)
        encoder.writeTimestamp(granularity: granularity, counterHeap: counterHeap, index: index)
    }
}

public struct MachineLearningPassScope: ~Copyable, ~Sendable, RecordingScope {
    public let encoder: any MTL4MachineLearningCommandEncoder
    fileprivate var residency: RecordingResidency
    fileprivate let accesses: BarrierTracker.Accesses

    init(encoder: any MTL4MachineLearningCommandEncoder, residency: consuming RecordingResidency, queue _: BarrierTracker, accesses: BarrierTracker.Accesses) {
        self.encoder = encoder
        self.residency = residency
        self.accesses = accesses
    }

    public mutating func setPipelineState(_ pipelineState: any MTL4MachineLearningPipelineState) {
        residency.retain(pipelineState)
        encoder.setPipelineState(pipelineState)
    }

    public mutating func setArgumentTable(_ table: (any MTL4ArgumentTable)?) {
        _ = table.map { residency.retain(table: $0) }
        encoder.setArgumentTable(table)
    }

    public mutating func dispatchNetwork(intermediatesHeap heap: any MTLHeap) {
        residency.retain(heap)
        encoder.dispatchNetwork(intermediatesHeap: heap)
    }

    public func barrier(afterEncoderStages: MTLStages, beforeEncoderStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) {
        encoder.barrier(afterEncoderStages: afterEncoderStages, beforeEncoderStages: beforeEncoderStages, visibilityOptions: visibilityOptions)
    }

    public func barrier(afterQueueStages: MTLStages, beforeStages: MTLStages, visibilityOptions: MTL4VisibilityOptions = [.device]) {
        encoder.barrier(afterQueueStages: afterQueueStages, beforeStages: beforeStages, visibilityOptions: visibilityOptions)
    }
}

public struct PassGraph: ~Copyable, ~Sendable {
    // --- [STATE]

    public let commandQueue: any MTL4CommandQueue
    public let commandBuffer: any MTL4CommandBuffer
    public var scratch: ScratchArena
    public var argumentTables: ArgumentTablePool
    public var residency = RecordingResidency()
    var measurements: PassMeasurements?
    let history: FrameHistory
    package var historyRevision: UInt64 { history.revision }
    var submittedHistory: [ObjectIdentifier: @Sendable () -> Void] = [:]
    private var tracker: BarrierTracker
    private var fences: FencePool

    init(
        commandQueue: any MTL4CommandQueue, commandBuffer: any MTL4CommandBuffer, scratch: consuming ScratchArena, argumentTables: consuming ArgumentTablePool, fences: consuming FencePool,
        tracker: BarrierTracker, history: FrameHistory
    ) {
        self.commandQueue = commandQueue
        self.commandBuffer = commandBuffer
        self.scratch = scratch
        self.argumentTables = argumentTables
        self.fences = fences
        self.tracker = tracker
        self.history = history
    }

    // --- [BINDINGS]

    public mutating func argumentTable(buffers: [BufferBinding] = [], textures: [(any MTLTexture)?] = [], samplers: [(any MTLSamplerState)?] = []) throws(MetalPipelineError) -> any MTL4ArgumentTable {
        try argumentTables.acquire(residency: &residency, buffers: buffers, textures: textures, samplers: samplers)
    }

    // --- [PASSES]

    package static func require(_ valid: Bool, subject: String = #function, message: @autoclosure () -> String = "Incompatible pass parameters or GPU resources") throws(MetalPipelineError) {
        switch valid {
        case true: ()
        case false: throw .init(subject: subject, reason: .invalidPassUsage(message()))
        }
    }

    public mutating func renderPass<Value>(
        descriptor: MTL4RenderPassDescriptor, label: String? = nil, attachmentStages: MTLStages = .fragment, usages: [PassResourceUsage] = [],
        _ body: (inout RenderPassScope) throws(MetalPipelineError) -> Value
    ) throws(MetalPipelineError) -> Value {
        let subject = label ?? "RenderPass"
        let outputs = try RenderAttachments(descriptor, device: commandQueue.device, label: subject, stages: attachmentStages).usages
        return try renderPass(descriptor: descriptor, label: label, outputs: outputs, usages: usages, body)
    }

    mutating func renderPass<Value>(
        descriptor: MTL4RenderPassDescriptor, label: String?, outputs: [PassResourceUsage], usages: [PassResourceUsage] = [], _ body: (inout RenderPassScope) throws(MetalPipelineError) -> Value
    ) throws(MetalPipelineError) -> Value {
        let subject = label ?? "RenderPass"
        let attachments = outputs.flatMap(\.storageRegions)
        let inputs = usages.flatMap(\.storageRegions)
        try Self.require(!StorageIdentity.overlaps(attachments, inputs), subject: subject, message: "Shader resources overlap a render attachment")
        let rasterizationRateMap = descriptor.rasterizationRateMap
        switch rasterizationRateMap {
        case let map? where map.device !== commandQueue.device: throw .init(subject: subject, reason: .invalidPassUsage("Rasterization rate map belongs to another Metal device"))
        case let map?: residency.retain(rasterizationRateMap: map)
        case nil: ()
        }
        let recording = try preparePass(usages + outputs, stages: BarrierTracker.renderStages, label: subject)
        switch commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) {
        case let encoder?:
            return try executePass(
                encoder: encoder, label: label, recording: recording,
                makeScope: { encoder, residency, queue, accesses in RenderPassScope(encoder: encoder, residency: residency, queue: queue, accesses: accesses, attachments: attachments) }, body)
        case nil: throw .init(subject: subject, reason: .resourceCreationFailed("MTL4RenderCommandEncoder"))
        }
    }

    public mutating func computePass<Value>(
        label: String? = nil, usages: [PassResourceUsage] = [], _ body: (inout ComputePassScope) throws(MetalPipelineError) -> Value
    ) throws(MetalPipelineError) -> Value {
        let recording = try preparePass(usages, stages: BarrierTracker.computeStages, label: label ?? "ComputePass")
        switch commandBuffer.makeComputeCommandEncoder() {
        case let encoder?: return try executePass(encoder: encoder, label: label, recording: recording, makeScope: ComputePassScope.init, body)
        case nil: throw .init(subject: label ?? "ComputePass", reason: .resourceCreationFailed("MTL4ComputeCommandEncoder"))
        }
    }

    public mutating func machineLearningPass<Value>(
        label: String? = nil, usages: [PassResourceUsage] = [], _ body: (inout MachineLearningPassScope) throws(MetalPipelineError) -> Value
    ) throws(MetalPipelineError) -> Value {
        let recording = try preparePass(usages, stages: .machineLearning, label: label ?? "MachineLearningPass")
        switch commandBuffer.makeMachineLearningCommandEncoder() {
        case let encoder?: return try executePass(encoder: encoder, label: label, recording: recording, makeScope: MachineLearningPassScope.init, body)
        case nil: throw .init(subject: label ?? "MachineLearningPass", reason: .resourceCreationFailed("MTL4MachineLearningCommandEncoder"))
        }
    }

    mutating func metalFXPass<Effect: AnyObject & Sendable>(
        _ effect: Effect, fence binding: ReferenceWritableKeyPath<Effect, (any MTLFence)?>, encode: (any MTL4CommandBuffer) -> Void, usages: [PassResourceUsage?]
    ) throws(MetalPipelineError) {
        let usages = usages.compactMap(\.self)
        try PassResourceUsage.validateTextureBindings(usages, label: "MetalFX")
        let supplied = effect[keyPath: binding]
        let fence: any MTLFence =
            switch supplied {
            case let fence? where fence.device === commandQueue.device: fence
            case .some: throw MetalPipelineError(subject: "MetalFX", reason: .invalidPassUsage("The fence belongs to another Metal device"))
            case nil: try fences.acquire()
            }
        let (accesses, dependencies) = try preparePass(usages, stages: .dispatch, label: "MetalFX", effect: ObjectIdentifier(effect))
        switch (dependencies.barriers.count, dependencies.fences.count) {
        case (0, 0): ()
        default:
            let encoder: any MTL4ComputeCommandEncoder =
                switch commandBuffer.makeComputeCommandEncoder() {
                case let encoder?: encoder
                case nil: throw .init(subject: "MetalFX", reason: .resourceCreationFailed("MTL4ComputeCommandEncoder"))
                }
            var waits = dependencies
            switch supplied {
            case let native?: waits.include(.metalFX(native), after: .dispatch, before: .dispatch, visibility: [])
            case nil: ()
            }
            waits.encodeBarriers(in: encoder, at: .queue)
            waits.encodeFenceWaits(in: encoder, residency: &residency)
            encoder.updateFence(fence, afterEncoderStages: .dispatch)
            encoder.endEncoding()
        }
        residency.retain(fence: fence)
        residency.retainReference(effect)
        switch supplied {
        case .some: encode(commandBuffer)
        case nil:
            effect[keyPath: binding] = fence
            defer { effect[keyPath: binding] = nil }
            encode(commandBuffer)
        }
        tracker.record(accesses, source: .metalFX(fence))
    }

    public mutating func writeTimestamp(counterHeap: any MTL4CounterHeap, index: Int) {
        residency.retain(counterHeap: counterHeap)
        commandBuffer.writeTimestamp(counterHeap: counterHeap, index: index)
    }

    // --- [LIFECYCLE]

    consuming func finish() -> FinishedPassGraph {
        FinishedPassGraph(
            scratch: scratch, argumentTables: argumentTables, fences: fences, tracker: tracker, retentions: residency.finalize(), measurements: measurements, submittedHistory: submittedHistory)
    }

    private mutating func preparePass(
        _ usages: [PassResourceUsage], stages: MTLStages, label: String, effect: ObjectIdentifier? = nil
    ) throws(MetalPipelineError) -> (BarrierTracker.Accesses, BarrierTracker.Dependencies) {
        try BarrierTracker.validate(usages, stages: stages, label: label)
        let device = commandQueue.device
        switch usages.first(where: { $0.resource.owningDevice.map { $0 !== device } ?? false }) {
        case .some: throw .init(subject: label, reason: .invalidPassUsage("Pass resources belong to another Metal device"))
        case nil: usages.forEach { residency.retain($0.resource) }
        }
        let accesses = BarrierTracker.Accesses(usages, effect: effect)
        let dependencies = tracker.dependencies(for: accesses)
        let aliases = dependencies.fences.values.filter { !$0.aliasStages.isEmpty }
        switch aliases.count {
        case 0: ()
        default:
            let encoder: any MTL4ComputeCommandEncoder =
                switch commandBuffer.makeComputeCommandEncoder() {
                case let encoder?: encoder
                case nil: throw .init(subject: "PassGraph", reason: .resourceCreationFailed("MTL4ComputeCommandEncoder"))
                }
            aliases.forEach { wait in
                residency.retain(fence: wait.fence)
                encoder.waitForFence(wait.fence, beforeEncoderStages: .dispatch)
            }
            let before = aliases.reduce(MTLStages()) { stages, wait in stages.union(wait.aliasStages) }
            encoder.barrier(afterStages: .dispatch, beforeQueueStages: before, visibilityOptions: .resourceAlias)
            encoder.endEncoding()
        }
        return (accesses, dependencies)
    }

    private mutating func executePass<Encoder: MTL4CommandEncoder, Scope: RecordingScope & ~Copyable, Value>(
        encoder: Encoder, label: String?, recording: (BarrierTracker.Accesses, BarrierTracker.Dependencies),
        makeScope: (Encoder, consuming RecordingResidency, BarrierTracker, BarrierTracker.Accesses) -> Scope, _ body: (inout Scope) throws(MetalPipelineError) -> Value
    ) throws(MetalPipelineError) -> Value {
        defer { encoder.endEncoding() }
        encoder.label = label
        let (accesses, dependencies) = recording
        dependencies.encodeBarriers(in: encoder, at: .queue)
        dependencies.encodeFenceWaits(in: encoder, residency: &residency)
        var scope = makeScope(encoder, exchange(&residency, with: RecordingResidency()), tracker, accesses)
        defer {
            swap(&residency, &scope.residency)
            tracker.record(scope.accesses, source: .encoder)
        }
        let value = try body(&scope)
        switch scope.recordingFailure {
        case let failure?: throw failure
        case nil: return value
        }
    }
}

struct FinishedPassGraph: ~Copyable {
    var scratch: ScratchArena
    var argumentTables: ArgumentTablePool
    var fences: FencePool
    var tracker: BarrierTracker
    let retentions: SubmissionRetentions
    let measurements: PassMeasurements?
    let submittedHistory: [ObjectIdentifier: @Sendable () -> Void]
}
