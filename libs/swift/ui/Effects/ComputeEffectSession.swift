internal import ConcurrencyExtras
@unsafe @preconcurrency public import Metal
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ComputeEffectSession: Sendable {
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
            let built = try ComputeEffectSession.texture(
                on: device, width: width, height: height, pixelFormat: pixelFormat, label: label, depth: depth, slices: slices, levels: levels, usage: usage)
            track(built)
            return built
        }

        public func pyramid(width: Int, height: Int, pixelFormat: MTLPixelFormat, levels count: Int = .max) throws(RenderingError) -> MipPyramid {
            let built = try MipPyramid(width: width, height: height, pixelFormat: pixelFormat, levels: count, on: device)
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
            try RenderingError.require(!grids.isEmpty, .parameters)
            let limit = device.maxThreadsPerThreadgroup
            let records = try grids.map { grid throws(RenderingError) -> MTLDispatchThreadsIndirectArguments in
                let group = threadsPerThreadgroup ?? MTLSize(width: min(grid.width, 32, limit.width), height: min(grid.height, 8, limit.height), depth: 1)
                try RenderingError.require(
                    group.width > 0 && group.height > 0 && group.depth > 0 && group.width <= limit.width && group.height <= limit.height && group.depth <= limit.depth, .parameters)
                return switch (UInt32(exactly: grid.width), UInt32(exactly: grid.height), UInt32(exactly: grid.depth)) {
                case (let width?, let height?, let depth?) where width > 0 && height > 0 && depth > 0:
                    MTLDispatchThreadsIndirectArguments(threadsPerGrid: (width, height, depth), threadsPerThreadgroup: (UInt32(group.width), UInt32(group.height), UInt32(group.depth)))
                default: throw .unmet(.parameters)
                }
            }
            return try buffer(copying: records.span, label: label)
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
        let retentions: SubmissionRetentions

        func resolve<Value: Sendable>(key: [ConcurrencyExtras.AnyHashableSendable], as _: Value.Type) -> (value: Value, retentions: SubmissionRetentions)? {
            self.key == key ? (value as? Value).map { ($0, retentions) } : nil
        }
    }

    private struct State {
        var queue: (any MTL4CommandQueue)?
        var revision: UInt64 = 0
        var epoch: UInt64 = 0
        var isResident = false
        var resources: [ResourceSlot: CachedEntry] = [:]

        var residentRoots: [ObjectIdentifier: any MTLAllocation] {
            let roots = isResident ? ResidencyLedger.roots(of: resources.values.lazy.flatMap(\.retentions.allocations)) : []
            return Dictionary(uniqueKeysWithValues: roots.map { root in (ObjectIdentifier(root), root) })
        }

        func requireQueue(_ queue: any MTL4CommandQueue, device: any MTLDevice) throws(RenderingError) {
            try RenderingError.require((self.queue ?? queue) === queue && queue.device === device, .sameRing)
        }

        mutating func evict(scope: [ConcurrencyExtras.AnyHashableSendable]) {
            epoch &+= 1
            resources = resources.filter { slot, _ in !slot.scope.starts(with: scope) }
        }
    }

    private final class Storage: Sendable {
        let ring: FrameRing?
        let held: Mutex<State>

        init(ring: FrameRing?) {
            self.ring = ring
            held = Mutex(State(queue: ring?.commandQueue))
        }

        deinit { held.withLock { state in change(&state) { $0.isResident = false } } }

        func change(_ state: inout State, _ edit: (inout State) -> Void) {
            let before = state.residentRoots
            edit(&state)
            let after = state.residentRoots
            let owner = ObjectIdentifier(self)
            ring?.residency.updatePersistent(adding: after.filter { before[$0.key] == nil }.map(\.value), removing: before.filter { after[$0.key] == nil }.map(\.value), owner: owner)
            ring?.residency.setRequested(!after.isEmpty, owner: owner)
        }
    }

    public let device: any MTLDevice
    private let storage: Storage
    private let scope: [ConcurrencyExtras.AnyHashableSendable]

    public convenience init(device: any MTLDevice) { self.init(device: device, storage: Storage(ring: nil), scope: []) }

    public convenience init(ring: FrameRing) { self.init(device: ring.device, storage: Storage(ring: ring), scope: []) }

    private init(device: any MTLDevice, storage: Storage, scope: [ConcurrencyExtras.AnyHashableSendable]) {
        self.device = device
        self.storage = storage
        self.scope = scope
    }

    public func instance(_ id: some Hashable & Sendable) -> ComputeEffectSession { ComputeEffectSession(device: device, storage: storage, scope: scope + [ConcurrencyExtras.AnyHashableSendable(id)]) }

    public var isResident: Bool {
        get { storage.held.withLock(\.isResident) }
        set { storage.held.withLock { state in storage.change(&state) { $0.isResident = newValue } } }
    }

    // --- [RESOURCES]

    public func resources<each Key: Hashable & Sendable, Value: Sendable>(
        of effect: Any.Type, for key: (repeat each Key), in graph: borrowing PassGraph, make: (Allocator) throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value {
        let signature = Self.signature(of: repeat each key)
        let slot = ResourceSlot(scope: scope, effect: ObjectIdentifier(effect))
        let queue = graph.commandQueue
        let revision = graph.historyRevision
        let reservation = try storage.held.withLock { state throws(RenderingError) in
            try state.requireQueue(queue, device: device)
            switch state.revision {
            case let previous where previous > revision: throw .cancelled
            case revision: ()
            default:
                storage.change(&state) { $0.evict(scope: []) }
                state.revision = revision
            }
            state.queue = queue
            let entry = state.resources[slot]
            return (epoch: state.epoch, prior: entry?.key, hit: entry?.resolve(key: signature, as: Value.self))
        }
        switch reservation.hit {
        case let hit?:
            graph.retainAllocations(hit.retentions)
            return hit.value
        case nil:
            let allocator = Allocator(device: device)
            let value = try make(allocator)
            let built = (value: value, retentions: allocator.seal())
            let currentRevision = graph.historyRevision
            let retained = try storage.held.withLock { state throws(RenderingError) -> (value: Value, retentions: SubmissionRetentions) in
                switch (state.epoch, currentRevision) {
                case (reservation.epoch, revision): ()
                default: throw .cancelled
                }
                try state.requireQueue(queue, device: device)
                let entry = state.resources[slot]
                switch entry?.resolve(key: signature, as: Value.self) {
                case let winner?: return winner
                case nil where entry?.key != reservation.prior: return built
                case nil:
                    storage.change(&state) { $0.resources[slot] = CachedEntry(key: signature, value: built.value, retentions: built.retentions) }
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
        of effect: Any.Type, width: Int, height: Int, pixelFormat: MTLPixelFormat, levels: Int = .max, in graph: borrowing PassGraph
    ) throws(RenderingError) -> MipPyramid {
        try resources(of: effect, for: (width, height, pixelFormat, min(max(levels, 1), MipPyramid.levelCount(width: width, height: height))), in: graph) { allocator throws(RenderingError) in
            try allocator.pyramid(width: width, height: height, pixelFormat: pixelFormat, levels: levels)
        }
    }

    public func reset() {
        storage.held.withLock { state in
            storage.change(&state) { $0.evict(scope: scope) }
            (state.queue, state.revision) = scope.isEmpty ? (storage.ring?.commandQueue, 0) : (state.queue, state.revision)
        }
    }

    // --- [ALLOCATION]

    public func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat, label: String, depth: Int? = nil, slices: Int? = nil, levels: Int = 1, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws(RenderingError) -> any MTLTexture {
        try Self.texture(on: device, width: width, height: height, pixelFormat: pixelFormat, label: label, depth: depth, slices: slices, levels: levels, usage: usage)
    }

    private static func texture(
        on device: any MTLDevice, width: Int, height: Int, pixelFormat: MTLPixelFormat, label: String, depth: Int?, slices: Int?, levels: Int, usage: MTLTextureUsage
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLTexture {
    internal func validateField(inputs: [any MTLTexture], device: any MTLDevice, formats: [MTLPixelFormat]? = nil, matchingSize: Bool = true) throws(RenderingError) {
        let compatible = [self] + inputs
        try RenderingError.require(compatible.allSatisfy { texture in texture.device === device }, .sameDevice)
        switch compatible.first(where: { texture in texture.textureType != .type2D }) {
        case let mismatched?: throw .unmet(.textureType(mismatched.textureType))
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
        case let invalid?: throw .unmet(.textureUsage(invalid.usage))
        case nil: ()
        }
    }
}
