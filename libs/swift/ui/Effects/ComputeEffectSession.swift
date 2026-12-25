internal import ConcurrencyExtras
@unsafe @preconcurrency public import Metal
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

internal final class AlternatingFrames<Frame: Sendable>: Sendable {
    private let turn: Mutex<(held: Frame, next: Frame)>

    init(_ make: () throws(RenderingError) -> Frame) throws(RenderingError) { turn = Mutex((held: try make(), next: try make())) }

    func advance(_ change: (inout Frame) -> Void = { _ in }) -> (held: Frame, next: Frame) {
        turn.withLock { frames in
            change(&frames.next)
            defer { frames = (frames.next, frames.held) }
            return frames
        }
    }
}

public final class ComputeEffectSession: Sendable {
    public enum ResidencyPolicy: Equatable, Hashable, Sendable {
        case resident
        case onDemand
        case dormant
    }

    public enum ResidencyState: Equatable, Hashable, Sendable {
        case resident
        case onDemand
        case dormant
        case fallback
    }

    public struct ResidencySnapshot: Equatable, Sendable {
        public let state: ResidencyState
        public let policy: ResidencyPolicy
        public let trackedAllocationCount: Int
        public let residentAllocationCount: Int
        public let allocatedSize: UInt64
        public let isBoundToRing: Bool
        public let memoryPressureRatio: Double
        public let fallbackError: RenderingError?
    }

    public final class Allocator: Sendable {
        public let device: any MTLDevice
        private let recorded = Mutex<SubmissionRetentions?>(.init())

        fileprivate init(device: any MTLDevice) { self.device = device }

        public func track(_ allocation: any MTLAllocation) { recorded.withLock { $0?.allocations.append(allocation) } }

        public func track(_ allocations: some Sequence<any MTLAllocation>) {
            let retentions = SubmissionRetentions(allocations: Array(allocations))
            recorded.withLock { $0?.allocations.append(contentsOf: retentions.allocations) }
        }

        public func texture(
            width: Int, height: Int, pixelFormat: MTLPixelFormat, label: String, depth: Int? = nil, slices: Int? = nil, levels: Int = 1, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
        ) throws(RenderingError) -> any MTLTexture {
            let built = try ComputeEffectSession.allocateTexture(
                on: device, width: width, height: height, pixelFormat: pixelFormat, label: label, depth: depth, slices: slices, levels: levels, usage: usage)
            track(built)
            return built
        }

        public func pyramid(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels count: Int) throws(RenderingError) -> (texture: any MTLTexture, levels: [any MTLTexture]) {
            let built = try ComputeEffectSession.allocatePyramid(on: device, width: width, height: height, pixelFormat: pixelFormat, levels: count)
            track(built.texture)
            return built
        }

        public func buffer<Element: BitwiseCopyable>(of type: Element.Type, count: Int, options: MTLResourceOptions = .storageModePrivate, label: String? = nil) throws(RenderingError) -> any MTLBuffer
        {
            let built = try device.buffer(of: type, count: count, options: options, label: label)
            track(built)
            return built
        }

        public func buffer(copying value: borrowing some BitwiseCopyable, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
            let built = try device.buffer(copying: value, label: label)
            track(built)
            return built
        }

        public func buffer<Element: BitwiseCopyable>(copying values: Span<Element>, label: String? = nil) throws(RenderingError) -> any MTLBuffer {
            let built = try device.buffer(copying: values, label: label)
            track(built)
            return built
        }

        public func seedArguments(_ grids: MTLSize..., label: String, threadsPerThreadgroup: MTLSize? = nil) throws(RenderingError) -> any MTLBuffer {
            let built = try ComputeEffectSession.allocateSeedArguments(on: device, grids: grids, label: label, threadsPerThreadgroup: threadsPerThreadgroup)
            track(built)
            return built
        }

        fileprivate func seal() -> SubmissionRetentions { recorded.withLock { $0.take() ?? SubmissionRetentions() } }
    }

    private struct ResourceSlot: Hashable {
        let scope: [ConcurrencyExtras.AnyHashableSendable]
        let effect: ObjectIdentifier
    }

    private struct CachedEntry {
        let key: [ConcurrencyExtras.AnyHashableSendable]
        let value: any Sendable
        let roots: [any MTLAllocation]
        let retentions: SubmissionRetentions

        func resolve<Value: Sendable>(key: [ConcurrencyExtras.AnyHashableSendable], as _: Value.Type) -> (value: Value, retentions: SubmissionRetentions)? {
            self.key == key ? (value as? Value).map { ($0, retentions) } : nil
        }
    }

    private struct AllocationReference {
        let allocation: any MTLAllocation
        var count: Int
    }

    private struct StorageState {
        var queue: (any MTL4CommandQueue)?
        weak var ring: FrameRing?
        var revision: UInt64 = 0
        var cacheEpoch: UInt64 = 0
        var policy: ResidencyPolicy
        var requested = false
        var resources: [ResourceSlot: CachedEntry] = [:]
        var manualRefs: [ObjectIdentifier: Int] = [:]
        var allocationRefs: [ObjectIdentifier: AllocationReference] = [:]

        func checkQueue(_ queue: any MTL4CommandQueue, device: any MTLDevice) throws(RenderingError) {
            try RenderingError.require((self.queue ?? queue) === queue && queue.device === device, .sameRing)
        }

        mutating func evict(scope: [ConcurrencyExtras.AnyHashableSendable]) -> [any MTLAllocation] {
            cacheEpoch &+= 1
            let evicted = resources.keys.filter { scope.isEmpty || $0.scope.starts(with: scope) }
            let released = evicted.flatMap { resources.removeValue(forKey: $0)?.roots ?? [] }
            return releaseRootIDs(released.map(ObjectIdentifier.init))
        }

        mutating func retainRoots(_ roots: [any MTLAllocation]) -> [any MTLAllocation] {
            roots.compactMap { root in
                let id = ObjectIdentifier(root)
                switch allocationRefs[id] {
                case .some:
                    allocationRefs[id]?.count += 1
                    return nil
                case nil:
                    allocationRefs[id] = AllocationReference(allocation: root, count: 1)
                    return root
                }
            }
        }

        mutating func releaseRootIDs(_ ids: [ObjectIdentifier]) -> [any MTLAllocation] {
            ids.compactMap { id in
                switch allocationRefs[id]?.count {
                case .some(1): return allocationRefs.removeValue(forKey: id)?.allocation
                case .some:
                    allocationRefs[id]?.count -= 1
                    return nil
                case nil: return nil
                }
            }
        }
    }

    private final class Storage: Sendable {
        let device: any MTLDevice
        let residencySet: (any MTLResidencySet)?
        let residencyCreationError: RenderingError?
        let held: Mutex<StorageState>

        init(device: any MTLDevice, policy: ResidencyPolicy, initialCapacity: Int, label: String) {
            self.device = device
            let descriptor = MTLResidencySetDescriptor()
            descriptor.label = label
            descriptor.initialCapacity = max(0, initialCapacity)
            let created = Result { () throws(RenderingError) in
                try RenderingError.bridging(as: { error in .creationFailed(.residencySet, error) }) { try device.makeResidencySet(descriptor: descriptor) }
            }
            switch created {
            case .success(let set):
                residencySet = set
                residencyCreationError = nil
            case .failure(let error):
                residencySet = nil
                residencyCreationError = error
            }
            held = Mutex(StorageState(policy: policy))
        }

        deinit {
            held.withLock { state in
                detach(in: &state)
                residencySet.map { set in
                    (state.requested ? set.endResidency : nil)?()
                    set.removeAllAllocations()
                    set.commit()
                }
            }
        }

        func detach(in state: inout StorageState) {
            switch (state.ring, state.policy) {
            case (let ring?, .resident): ring.residency.updatePersistent(removing: state.allocationRefs.values.lazy.map(\.allocation), owner: ObjectIdentifier(self))
            default: ()
            }
            state.ring = nil
        }

        func applyResidencyDiff(in state: inout StorageState, adding added: [any MTLAllocation] = [], removing removed: [any MTLAllocation] = []) {
            residencySet.map { ResidencyLedger.applyChanges(to: $0, adding: added, removing: removed) }
            switch (state.ring, state.policy) {
            case (let ring?, .resident): ring.residency.updatePersistent(adding: added, removing: removed, owner: ObjectIdentifier(self))
            default: ()
            }
            syncPhase(in: &state)
        }

        func syncPhase(in state: inout StorageState) {
            let desired = state.policy == .resident && !state.allocationRefs.isEmpty
            switch (residencySet, state.requested, desired) {
            case (let set?, false, true):
                set.requestResidency()
                state.requested = true
            case (let set?, true, false):
                set.endResidency()
                state.requested = false
            default: ()
            }
        }
    }

    public let device: any MTLDevice
    private let storage: Storage
    private let scope: [ConcurrencyExtras.AnyHashableSendable]

    public convenience init(device: any MTLDevice, residencyPolicy: ResidencyPolicy = .resident, initialCapacity: Int = 16, label: String = "Effects.ComputeSession") {
        self.init(device: device, storage: Storage(device: device, policy: residencyPolicy, initialCapacity: initialCapacity, label: label), scope: [])
    }

    public convenience init(ring: FrameRing, residencyPolicy: ResidencyPolicy = .resident, initialCapacity: Int = 16, label: String = "Effects.ComputeSession") throws(RenderingError) {
        self.init(device: ring.device, residencyPolicy: residencyPolicy, initialCapacity: initialCapacity, label: label)
        try bind(to: ring)
    }

    private init(device: any MTLDevice, storage: Storage, scope: [ConcurrencyExtras.AnyHashableSendable]) {
        self.device = device
        self.storage = storage
        self.scope = scope
    }

    public func instance(_ id: some Hashable & Sendable) -> ComputeEffectSession { ComputeEffectSession(device: device, storage: storage, scope: scope + [ConcurrencyExtras.AnyHashableSendable(id)]) }

    private static func residentRoots(of allocations: some Sequence<any MTLAllocation>, device: any MTLDevice) throws(RenderingError) -> [any MTLAllocation] {
        let roots = ResidencyLedger.roots(of: allocations)
        try RenderingError.require(!roots.contains(where: { $0.owningDevice.map { $0 !== device } ?? false }), .sameDevice)
        return roots
    }

    // --- [RESIDENCY]

    public var residencyPolicy: ResidencyPolicy { storage.held.withLock(\.policy) }

    public var residency: ResidencySnapshot {
        storage.held.withLock { state in
            let allocated = storage.residencySet?.allocatedSize ?? 0
            let limit = device.recommendedMaxWorkingSetSize
            let ratio = limit > 0 ? Double(allocated) / Double(limit) : 0
            let resolvedState: ResidencyState =
                switch (storage.residencySet, state.policy) {
                case (nil, _): .fallback
                case (.some, .resident): state.requested ? .resident : .dormant
                case (.some, .onDemand): .onDemand
                case (.some, .dormant): .dormant
                }
            return ResidencySnapshot(
                state: resolvedState, policy: state.policy, trackedAllocationCount: state.allocationRefs.count, residentAllocationCount: storage.residencySet?.allocationCount ?? 0,
                allocatedSize: allocated, isBoundToRing: state.ring != nil, memoryPressureRatio: ratio, fallbackError: storage.residencyCreationError)
        }
    }

    public func setResidencyPolicy(_ policy: ResidencyPolicy) {
        storage.held.withLock { state in
            let previous = state.policy
            state.policy = policy
            switch (state.ring, previous == .resident, policy == .resident) {
            case (let ring?, false, true): ring.residency.updatePersistent(adding: state.allocationRefs.values.lazy.map(\.allocation), owner: ObjectIdentifier(storage))
            case (let ring?, true, false): ring.residency.updatePersistent(removing: state.allocationRefs.values.lazy.map(\.allocation), owner: ObjectIdentifier(storage))
            default: ()
            }
            storage.syncPhase(in: &state)
        }
    }

    public func requestResidency() { setResidencyPolicy(.resident) }

    public func endResidency() { setResidencyPolicy(.dormant) }

    public func bind(to ring: FrameRing) throws(RenderingError) {
        try RenderingError.require(ring.device === device, .sameDevice)
        try storage.held.withLock { state throws(RenderingError) in
            switch (state.ring, state.queue) {
            case (let bound?, _) where bound === ring: ()
            case (.some, _): throw .init(.unmet(.sameRing))
            case (nil, let boundQueue?) where boundQueue !== ring.commandQueue: throw .init(.unmet(.sameRing))
            case (nil, _):
                state.ring = ring
                state.queue = ring.commandQueue
                switch state.policy {
                case .resident: ring.residency.updatePersistent(adding: state.allocationRefs.values.lazy.map(\.allocation), owner: ObjectIdentifier(storage))
                case .onDemand, .dormant: ()
                }
            }
        }
    }

    public func detachFromRing() { storage.held.withLock { storage.detach(in: &$0) } }

    public func track(_ allocations: some Sequence<any MTLAllocation>) throws(RenderingError) {
        let roots = try Self.residentRoots(of: allocations, device: device)
        storage.held.withLock { state in
            roots.forEach { root in state.manualRefs[ObjectIdentifier(root), default: 0] += 1 }
            let added = state.retainRoots(roots)
            storage.applyResidencyDiff(in: &state, adding: added)
        }
    }

    public func untrack(_ allocations: some Sequence<any MTLAllocation>) {
        let roots = ResidencyLedger.roots(of: allocations)
        storage.held.withLock { state in
            let releasedIDs: [ObjectIdentifier] = roots.compactMap { root in
                let id = ObjectIdentifier(root)
                switch state.manualRefs[id] {
                case .some(1):
                    state.manualRefs.removeValue(forKey: id)
                    return id
                case .some:
                    state.manualRefs[id]? -= 1
                    return id
                case nil: return nil
                }
            }
            let removed = state.releaseRootIDs(releasedIDs)
            storage.applyResidencyDiff(in: &state, removing: removed)
        }
    }

    public func useResidency(in graph: borrowing PassGraph) throws(RenderingError) {
        let queue = graph.commandQueue
        let retentions = try storage.held.withLock { state throws(RenderingError) in
            try state.checkQueue(queue, device: device)
            return SubmissionRetentions(allocations: state.resources.values.flatMap(\.retentions.allocations) + state.manualRefs.keys.compactMap { state.allocationRefs[$0]?.allocation })
        }
        graph.retainAllocations(retentions)
    }

    // --- [RESOURCES]

    public func resources<each Key: Hashable & Sendable, Value: Sendable>(
        of effect: Any.Type, for key: (repeat each Key), in graph: borrowing PassGraph, make: (Allocator) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        let signature = Self.signature(of: repeat each key)
        return try cached(of: effect, signature: signature, in: graph) { () throws(RenderingError) in
            let allocator = Allocator(device: device)
            let value = try make(allocator)
            return (value, allocator.seal())
        }
    }

    public func resources<each Key: Hashable & Sendable, Value: Sendable>(
        of effect: Any.Type, for key: (repeat each Key), in graph: borrowing PassGraph, allocations: (Value) -> [any MTLAllocation], make: () throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        let signature = Self.signature(of: repeat each key)
        return try cached(of: effect, signature: signature, in: graph) { () throws(RenderingError) in
            let value = try make()
            return (value, SubmissionRetentions(allocations: allocations(value)))
        }
    }

    private func cached<Value: Sendable>(
        of effect: Any.Type, signature: [ConcurrencyExtras.AnyHashableSendable], in graph: borrowing PassGraph, build: () throws(RenderingError) -> (value: Value, retentions: SubmissionRetentions)
    ) throws(RenderingError) -> Value {
        let queue = graph.commandQueue
        let revision = graph.historyRevision
        let slot = ResourceSlot(scope: scope, effect: ObjectIdentifier(effect))
        let reservation = try storage.held.withLock { state throws(RenderingError) in
            try state.checkQueue(queue, device: device)
            switch state.revision {
            case let previous where previous > revision: throw .init(.cancelled)
            case revision: ()
            default:
                let removed = state.evict(scope: [])
                state.revision = revision
                storage.applyResidencyDiff(in: &state, removing: removed)
            }
            state.queue = queue
            let entry = state.resources[slot]
            return (epoch: state.cacheEpoch, prior: entry?.key, hit: entry?.resolve(key: signature, as: Value.self))
        }
        switch reservation.hit {
        case let hit?:
            graph.retainAllocations(hit.retentions)
            return hit.value
        case nil:
            let built = try build()
            let roots = try Self.residentRoots(of: built.retentions.allocations, device: device)
            let currentRevision = graph.historyRevision
            let retained = try storage.held.withLock { state throws(RenderingError) -> (value: Value, retentions: SubmissionRetentions) in
                switch (state.cacheEpoch, currentRevision) {
                case (reservation.epoch, revision): ()
                default: throw .init(.cancelled)
                }
                try state.checkQueue(queue, device: device)
                let entry = state.resources[slot]
                switch entry?.resolve(key: signature, as: Value.self) {
                case let winner?: return winner
                case nil where entry?.key != reservation.prior: return built
                case nil:
                    let added = state.retainRoots(roots)
                    let removed = state.releaseRootIDs(entry?.roots.map(ObjectIdentifier.init) ?? [])
                    state.resources[slot] = CachedEntry(key: signature, value: built.value, roots: roots, retentions: built.retentions)
                    storage.applyResidencyDiff(in: &state, adding: added, removing: removed)
                    return built
                }
            }
            graph.retainAllocations(retained.retentions)
            return retained.value
        }
    }

    private static func signature<each Key: Hashable & Sendable>(of key: repeat each Key) -> [ConcurrencyExtras.AnyHashableSendable] {
        var values = [ConcurrencyExtras.AnyHashableSendable(ObjectIdentifier((repeat each Key).self))]
        repeat values.append(ConcurrencyExtras.AnyHashableSendable(each key))
        return values
    }

    public func pyramid(
        of effect: Any.Type, width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int, in graph: inout PassGraph
    ) throws(RenderingError) -> (texture: any MTLTexture, levels: [any MTLTexture]) {
        let count = min(max(levels, 1), max(1, Int.bitWidth - max(width, height).leadingZeroBitCount))
        let pyramid = try resources(of: effect, for: (width, height, pixelFormat, count), in: graph) { allocator throws(RenderingError) in
            try allocator.pyramid(width: width, height: height, pixelFormat: pixelFormat, levels: count)
        }
        graph.residency.retain(pyramid.texture)
        return pyramid
    }

    public func reset() {
        storage.held.withLock { state in
            (state.queue, state.revision) = scope.isEmpty ? (state.ring?.commandQueue, 0) : (state.queue, state.revision)
            let removed = state.evict(scope: scope)
            storage.applyResidencyDiff(in: &state, removing: removed)
        }
    }

    // --- [ALLOCATION]

    public func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat, label: String, depth: Int? = nil, slices: Int? = nil, levels: Int = 1, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> any MTLTexture {
        try Self.allocateTexture(on: device, width: width, height: height, pixelFormat: pixelFormat, label: label, depth: depth, slices: slices, levels: levels, usage: usage)
    }

    private static func allocateTexture(
        on device: any MTLDevice, width: Int, height: Int, pixelFormat: MTLPixelFormat, label: String, depth: Int? = nil, slices: Int? = nil, levels: Int = 1,
        usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.textureType = depth != nil ? .type3D : slices != nil ? .type2DArray : .type2D
        descriptor.depth = depth ?? 1
        descriptor.arrayLength = slices ?? 1
        descriptor.mipmapLevelCount = levels
        descriptor.usage = usage
        descriptor.storageMode = .private
        return try device.texture(descriptor, label: label)
    }

    public func makePyramid(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels count: Int) throws(RenderingError) -> (texture: any MTLTexture, levels: [any MTLTexture]) {
        try Self.allocatePyramid(on: device, width: width, height: height, pixelFormat: pixelFormat, levels: count)
    }

    private static func allocatePyramid(
        on device: any MTLDevice, width: Int, height: Int, pixelFormat: MTLPixelFormat, levels count: Int
    ) throws(RenderingError) -> (texture: any MTLTexture, levels: [any MTLTexture]) {
        try RenderingError.require(count > 0, .parameters)
        let texture = try allocateTexture(on: device, width: width, height: height, pixelFormat: pixelFormat, label: "Effects.Pyramid", levels: count)
        let levels = try (0..<count).map { level throws(RenderingError) in
            try created(
                texture.makeTextureView(pixelFormat: pixelFormat, textureType: .type2D, levels: level..<(level + 1), slices: 0..<1),
                .texture(width: max(1, width >> level), height: max(1, height >> level)), label: "Effects.Pyramid.\(level)")
        }
        return (texture: texture, levels: levels)
    }

    private static func created<Resource: MTLResource>(_ resource: Resource?, _ missing: RenderingError.Resource, label: String) throws(RenderingError) -> Resource {
        resource?.label = label
        return switch resource {
        case let resource?: resource
        case nil: throw RenderingError(.unavailable(missing))
        }
    }

    public func seedArguments(_ grids: MTLSize..., label: String, threadsPerThreadgroup: MTLSize? = nil) throws(RenderingError) -> any MTLBuffer {
        try Self.allocateSeedArguments(on: device, grids: grids, label: label, threadsPerThreadgroup: threadsPerThreadgroup)
    }

    private static func allocateSeedArguments(on device: any MTLDevice, grids: [MTLSize], label: String, threadsPerThreadgroup explicitGroup: MTLSize?) throws(RenderingError) -> any MTLBuffer {
        try RenderingError.require(!grids.isEmpty, .parameters)
        let limit = device.maxThreadsPerThreadgroup
        let records = try grids.map { grid throws(RenderingError) -> MTLDispatchThreadsIndirectArguments in
            let (width, height, depth): (UInt32, UInt32, UInt32) =
                switch (UInt32(exactly: grid.width), UInt32(exactly: grid.height), UInt32(exactly: grid.depth)) {
                case (let width?, let height?, let depth?) where width > 0 && height > 0 && depth > 0: (width, height, depth)
                default: throw .init(.unmet(.parameters))
                }
            let group: MTLSize =
                switch explicitGroup {
                case let chosen?:
                    try { () throws(RenderingError) in
                        try RenderingError.require(
                            chosen.width > 0 && chosen.height > 0 && chosen.depth > 0 && chosen.width <= limit.width && chosen.height <= limit.height && chosen.depth <= limit.depth, .parameters)
                        return chosen
                    }()
                case nil: MTLSize(width: min(grid.width, min(32, limit.width)), height: min(grid.height, min(8, limit.height)), depth: 1)
                }
            return MTLDispatchThreadsIndirectArguments(threadsPerGrid: (width, height, depth), threadsPerThreadgroup: (UInt32(group.width), UInt32(group.height), UInt32(group.depth)))
        }
        return try device.buffer(copying: records.span, label: label)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    internal func validateField(inputs: [any MTLTexture], device: any MTLDevice, formats: [MTLPixelFormat]? = nil, matchingSize: Bool = true) throws(RenderingError) {
        let compatible = [self] + inputs
        try RenderingError.require(compatible.allSatisfy { texture in texture.device === device }, .sameDevice)
        switch compatible.first(where: { texture in texture.textureType != .type2D }) {
        case let mismatched?: throw .init(.unmet(.textureType(mismatched.textureType)))
        case nil: ()
        }
        try RenderingError.require(!matchingSize || compatible.allSatisfy { texture in texture.width == width && texture.height == height }, .matchingExtent)
        try RenderingError.require(!inputs.contains { input in StorageIdentity.overlaps(input, self) }, .disjointStorage)
        try RenderingError.require(formats?.contains(pixelFormat) ?? true, .pixelFormat(pixelFormat))
    }

    internal func validateWrite(inputs: [any MTLTexture] = [], device: (any MTLDevice)? = nil, matchingSize: Bool = true, usage required: MTLTextureUsage = .shaderWrite) throws(RenderingError) {
        try validateField(inputs: inputs, device: device ?? self.device, matchingSize: matchingSize)
        try RenderingError.require(usage == .unknown || usage.contains(required), .textureUsage(usage))
        let sampled = required.contains(.shaderWrite) ? [self] + inputs : inputs
        try RenderingError.require(sampled.allSatisfy { !$0.isFramebufferOnly }, .framebufferAccess)
        try RenderingError.require(sampled.allSatisfy { $0.storageMode != .memoryless }, .storageMode(.memoryless))
        switch inputs.first(where: { image in image.usage != .unknown && !image.usage.contains(.shaderRead) }) {
        case let invalid?: throw .init(.unmet(.textureUsage(invalid.usage)))
        case nil: ()
        }
    }
}
