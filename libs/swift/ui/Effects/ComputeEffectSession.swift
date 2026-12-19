internal import ConcurrencyExtras
@unsafe @preconcurrency public import Metal
public import Rendering
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public final class ComputeEffectSession: Sendable {
    // --- [TYPES]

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
        private enum Lifecycle {
            case open
            case sealed
        }

        private struct Ledger: Sendable {
            var allocations: [any MTLAllocation] = []
            var lifecycle = Lifecycle.open
        }

        public let device: any MTLDevice
        private let recorded = Mutex(Ledger())

        fileprivate init(device: any MTLDevice) { self.device = device }

        public func track(_ allocation: any MTLAllocation) {
            recorded.withLock { held in
                switch held.lifecycle {
                case .open: held.allocations.append(allocation)
                case .sealed: ()
                }
            }
        }

        public func track(_ allocations: some Sequence<any MTLAllocation>) {
            recorded.withLock { held in
                switch held.lifecycle {
                case .open: held.allocations.append(contentsOf: allocations)
                case .sealed: ()
                }
            }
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

        fileprivate func seal() -> [any MTLAllocation] {
            recorded.withLock { held in
                held.lifecycle = .sealed
                return held
            }.allocations
        }
    }

    // --- [STATE]

    public let device: any MTLDevice
    private let storage: Storage
    private let scope: [ConcurrencyExtras.AnyHashableSendable]

    private struct ResourceSlot: Hashable {
        let scope: [ConcurrencyExtras.AnyHashableSendable]
        let effect: ObjectIdentifier
    }

    private enum ResidencyPhase {
        case inactive
        case active
    }

    private struct CachedEntry {
        let key: [ConcurrencyExtras.AnyHashableSendable]
        let value: any Sendable
        let rootIDs: [ObjectIdentifier]
    }

    private struct AllocationReference {
        let allocation: any MTLAllocation
        var count: Int
    }

    private struct StorageState {
        var queue: (any MTL4CommandQueue)?
        weak var ring: FrameRing?
        var revision: UInt64 = 0
        var policy: ResidencyPolicy
        var phase = ResidencyPhase.inactive
        var resources: [ResourceSlot: CachedEntry] = [:]
        var manualRefs: [ObjectIdentifier: Int] = [:]
        var allocationRefs: [ObjectIdentifier: AllocationReference] = [:]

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
                let allocations = state.allocationRefs.values.map(\.allocation)
                state.ring?.residency.removePersistent(allocations)
                switch (residencySet, state.phase) {
                case (let set?, .active):
                    set.endResidency()
                    set.removeAllAllocations()
                    set.commit()
                case (let set?, .inactive):
                    set.removeAllAllocations()
                    set.commit()
                case (nil, _): ()
                }
                state.phase = .inactive
                state.ring = nil
                state.allocationRefs.removeAll()
                state.resources.removeAll()
                state.manualRefs.removeAll()
            }
        }

        func applyResidencyDiff(in state: inout StorageState, adding added: [any MTLAllocation] = [], removing removed: [any MTLAllocation] = []) {
            switch (residencySet, added.first, removed.first) {
            case (let set?, .some, .some):
                set.addAllocations(added)
                set.removeAllocations(removed)
                set.commit()
            case (let set?, .some, nil):
                set.addAllocations(added)
                set.commit()
            case (let set?, nil, .some):
                set.removeAllocations(removed)
                set.commit()
            case (nil, _, _), (.some, nil, nil): ()
            }
            switch (state.ring, state.policy) {
            case (let ring?, .resident):
                ring.residency.registerPersistent(added)
                ring.residency.removePersistent(removed)
            case (let ring?, .onDemand), (let ring?, .dormant): ring.residency.removePersistent(removed)
            case (nil, _): ()
            }
            syncPhase(in: &state)
        }

        func syncPhase(in state: inout StorageState) {
            let wantsExplicit: ResidencyPhase = state.policy == .resident && !state.allocationRefs.isEmpty ? .active : .inactive
            switch (residencySet, state.phase, wantsExplicit) {
            case (let set?, .inactive, .active):
                set.requestResidency()
                state.phase = .active
            case (let set?, .active, .inactive):
                set.endResidency()
                state.phase = .inactive
            case (nil, _, _), (_, .active, .active), (_, .inactive, .inactive): ()
            }
        }
    }

    // --- [INITIALIZATION]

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

    // --- [RESIDENCY]

    public var residencyPolicy: ResidencyPolicy { storage.held.withLock(\.policy) }

    public var residency: ResidencySnapshot {
        storage.held.withLock { state in
            let allocated = storage.residencySet?.allocatedSize ?? 0
            let limit = device.recommendedMaxWorkingSetSize
            let ratio = limit > 0 ? Double(allocated) / Double(limit) : 0
            let resolvedState: ResidencyState =
                switch (storage.residencySet, state.policy, state.phase) {
                case (nil, _, _): .fallback
                case (.some, .resident, .active): .resident
                case (.some, .resident, .inactive): state.allocationRefs.isEmpty ? .dormant : .resident
                case (.some, .onDemand, _): .onDemand
                case (.some, .dormant, _): .dormant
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
            let all = state.allocationRefs.values.map(\.allocation)
            switch (state.ring, previous, policy) {
            case (let ring?, .onDemand, .resident), (let ring?, .dormant, .resident): ring.residency.registerPersistent(all)
            case (let ring?, .resident, .onDemand), (let ring?, .resident, .dormant): ring.residency.removePersistent(all)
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
                case .resident: ring.residency.registerPersistent(state.allocationRefs.values.map(\.allocation))
                case .onDemand, .dormant: ()
                }
            }
        }
    }

    public func detachFromRing() {
        storage.held.withLock { state in
            let allocations = state.allocationRefs.values.map(\.allocation)
            state.ring?.residency.removePersistent(allocations)
            state.ring = nil
        }
    }

    public func track(_ allocations: some Sequence<any MTLAllocation>) throws(RenderingError) {
        let roots = try Self.residentRoots(of: allocations, device: device)
        storage.held.withLock { state in
            roots.forEach { root in state.manualRefs[ObjectIdentifier(root), default: 0] += 1 }
            let added = state.retainRoots(roots)
            storage.applyResidencyDiff(in: &state, adding: added)
        }
    }

    public func untrack(_ allocations: some Sequence<any MTLAllocation>) {
        let roots = Self.residentRootsUnchecked(of: allocations)
        storage.held.withLock { state in
            let releasedIDs: [ObjectIdentifier] = roots.compactMap { root in
                let id = ObjectIdentifier(root)
                switch state.manualRefs[id] {
                case .some(1):
                    state.manualRefs.removeValue(forKey: id)
                    return id
                case .some:
                    state.manualRefs[id]? -= 1
                    return nil
                case nil: return nil
                }
            }
            let removed = state.releaseRootIDs(releasedIDs)
            storage.applyResidencyDiff(in: &state, removing: removed)
        }
    }

    public func useResidency(in graph: borrowing PassGraph) throws(RenderingError) {
        let queue = graph.commandQueue
        let commandBuffer = graph.commandBuffer
        let setToAttach: (any MTLResidencySet)? = try storage.held.withLock { state throws(RenderingError) in
            switch state.queue ?? queue {
            case let bound where bound === queue && queue.device === device: ()
            default: throw .init(.unmet(.sameRing))
            }
            storage.syncPhase(in: &state)
            let coveredByRing = state.ring != nil && state.policy == .resident
            return switch (storage.residencySet, state.allocationRefs.first) {
            case (let set?, .some) where !coveredByRing: set
            default: nil
            }
        }
        switch setToAttach {
        case let set?: commandBuffer.useResidencySet(set)
        case nil: ()
        }
    }

    public func reset() {
        storage.held.withLock { state in
            switch scope.first {
            case nil:
                let released = state.resources.values.flatMap(\.rootIDs)
                state.resources.removeAll(keepingCapacity: true)
                state.queue = state.ring?.commandQueue
                state.revision = 0
                let removed = state.releaseRootIDs(released)
                storage.applyResidencyDiff(in: &state, removing: removed)
            case .some:
                let evicted = state.resources.filter { entry in entry.key.scope.starts(with: scope) }
                let released = evicted.values.flatMap(\.rootIDs)
                evicted.keys.forEach { slot in state.resources.removeValue(forKey: slot) }
                let removed = state.releaseRootIDs(released)
                storage.applyResidencyDiff(in: &state, removing: removed)
            }
        }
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
            return (value, allocations(value))
        }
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

    public func makePyramid(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels count: Int) throws(RenderingError) -> (texture: any MTLTexture, levels: [any MTLTexture]) {
        try Self.allocatePyramid(on: device, width: width, height: height, pixelFormat: pixelFormat, levels: count)
    }

    public func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat, label: String, depth: Int? = nil, slices: Int? = nil, levels: Int = 1, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> any MTLTexture {
        try Self.allocateTexture(on: device, width: width, height: height, pixelFormat: pixelFormat, label: label, depth: depth, slices: slices, levels: levels, usage: usage)
    }

    public func seedArguments(_ grids: MTLSize..., label: String, threadsPerThreadgroup: MTLSize? = nil) throws(RenderingError) -> any MTLBuffer {
        try Self.allocateSeedArguments(on: device, grids: grids, label: label, threadsPerThreadgroup: threadsPerThreadgroup)
    }

    // --- [INTERNALS]

    private func cached<Value: Sendable>(
        of effect: Any.Type, signature: [ConcurrencyExtras.AnyHashableSendable], in graph: borrowing PassGraph, build: () throws(RenderingError) -> (value: Value, allocations: [any MTLAllocation])
    ) throws(RenderingError) -> Value {
        let queue = graph.commandQueue
        let revision = graph.historyRevision
        let slot = ResourceSlot(scope: scope, effect: ObjectIdentifier(effect))
        let existing: Value? = try storage.held.withLock { state throws(RenderingError) in
            switch state.queue ?? queue {
            case let bound where bound === queue && queue.device === device: ()
            default: throw .init(.unmet(.sameRing))
            }
            switch state.revision {
            case revision: ()
            default:
                let released = state.resources.values.flatMap(\.rootIDs)
                state.resources.removeAll(keepingCapacity: true)
                state.revision = revision
                let removed = state.releaseRootIDs(released)
                storage.applyResidencyDiff(in: &state, removing: removed)
            }
            return state.resources[slot].flatMap { entry in entry.key == signature ? entry.value as? Value : nil }
        }
        let resolved: Value =
            switch existing {
            case let hit?: hit
            case nil:
                try { () throws(RenderingError) in
                    let built = try build()
                    let roots = try Self.residentRoots(of: built.allocations, device: device)
                    let rootIDs = roots.map(ObjectIdentifier.init)
                    return try storage.held.withLock { state throws(RenderingError) in
                        switch state.queue ?? queue {
                        case let bound where bound === queue && queue.device === device: ()
                        default: throw .init(.unmet(.sameRing))
                        }
                        switch state.revision {
                        case revision: ()
                        default:
                            let released = state.resources.values.flatMap(\.rootIDs)
                            state.resources.removeAll(keepingCapacity: true)
                            state.revision = revision
                            let removed = state.releaseRootIDs(released)
                            storage.applyResidencyDiff(in: &state, removing: removed)
                        }
                        switch state.resources[slot].flatMap({ entry in entry.key == signature ? entry.value as? Value : nil }) {
                        case let winner?: return winner
                        case nil:
                            let replaced = state.resources[slot]?.rootIDs ?? []
                            let added = state.retainRoots(roots)
                            let removed = state.releaseRootIDs(replaced)
                            state.queue = queue
                            state.resources[slot] = CachedEntry(key: signature, value: built.value, rootIDs: rootIDs)
                            storage.applyResidencyDiff(in: &state, adding: added, removing: removed)
                            return built.value
                        }
                    }
                }()
            }
        try useResidency(in: graph)
        return resolved
    }

    private static func signature<each Key: Hashable & Sendable>(of key: repeat each Key) -> [ConcurrencyExtras.AnyHashableSendable] {
        var values = [ConcurrencyExtras.AnyHashableSendable(ObjectIdentifier((repeat each Key).self))]
        repeat values.append(ConcurrencyExtras.AnyHashableSendable(each key))
        return values
    }

    private static func owningDevice(of allocation: any MTLAllocation) -> (any MTLDevice)? {
        switch allocation {
        case let resource as any MTLResource: resource.device
        case let heap as any MTLHeap: heap.device
        case let pipeline as any MTLComputePipelineState: pipeline.device
        case let pipeline as any MTLRenderPipelineState: pipeline.device
        case let pipeline as any MTL4MachineLearningPipelineState: pipeline.device
        default: nil
        }
    }

    private static func rootAllocations(of allocation: any MTLAllocation) -> [any MTLAllocation] {
        switch allocation {
        case let texture as any MTLTexture where texture.storageMode == .memoryless: []
        case let texture as any MTLTexture:
            switch texture.parent {
            case let parent?: rootAllocations(of: parent)
            case nil:
                {
                    let backing: any MTLAllocation = texture.buffer ?? texture
                    return [(backing as? any MTLResource)?.heap ?? backing]
                }()
            }
        case let tensor as any MTLTensor:
            {
                let primary: any MTLAllocation = tensor.buffer ?? tensor
                let primaryRoot: any MTLAllocation = (primary as? any MTLResource)?.heap ?? primary
                return [primaryRoot] + tensor.auxiliaryPlanes.compactMap(\.buffer).flatMap(rootAllocations(of:))
            }()
        case let resource as any MTLResource: [resource.heap ?? resource]
        default: [allocation]
        }
    }

    private static func residentRoots(of allocations: some Sequence<any MTLAllocation>, device: any MTLDevice) throws(RenderingError) -> [any MTLAllocation] {
        let flattened = allocations.flatMap(rootAllocations(of:))
        switch flattened.first(where: { root in owningDevice(of: root).map { owner in owner !== device } ?? false }) {
        case .some: throw .init(.unmet(.sameDevice))
        case nil:
            var seen: Set<ObjectIdentifier> = []
            return flattened.filter { root in seen.insert(ObjectIdentifier(root)).inserted }
        }
    }

    private static func residentRootsUnchecked(of allocations: some Sequence<any MTLAllocation>) -> [any MTLAllocation] {
        var seen: Set<ObjectIdentifier> = []
        return allocations.flatMap(rootAllocations(of:)).filter { root in seen.insert(ObjectIdentifier(root)).inserted }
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

    private static func created<Resource: MTLResource>(_ resource: Resource?, _ missing: RenderingError.Resource, label: String) throws(RenderingError) -> Resource {
        resource?.label = label
        return switch resource {
        case let resource?: resource
        case nil: throw RenderingError(.unavailable(missing))
        }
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
        try RenderingError.require(usage.contains(required), .textureUsage(usage))
        switch inputs.first(where: { image in image.usage != .unknown && !image.usage.contains(.shaderRead) }) {
        case let invalid?: throw .init(.unmet(.textureUsage(invalid.usage)))
        case nil: ()
        }
    }
}
