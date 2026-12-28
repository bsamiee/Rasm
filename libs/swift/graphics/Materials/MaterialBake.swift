internal import Concurrency
public import MaterialsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SchedulingLayout
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialBake: Sendable {
    public struct Plane: Sendable {
        public var texture: any MTLTexture
        public var lanes: [material_lane]
        private let isWhole: Bool

        public init(_ property: material_property, into texture: any MTLTexture, range: ClosedRange<Float> = 0...0) {
            (self.texture, isWhole) = (texture, true)
            lanes = [material_lane(property: property, lane: 0, least: range.lowerBound, most: range.upperBound)]
        }

        public init(_ lanes: [material_lane], into texture: any MTLTexture) { (self.texture, self.lanes, isWhole) = (texture, lanes, false) }

        @unsafe fileprivate func record(in library: MaterialLibrary) throws(RenderingError) -> material_plane {
            var plane = unsafe material_plane()
            let limit = MemoryLayout.size(ofValue: unsafe plane.lanes) / MemoryLayout<material_lane>.stride
            try RenderingError.require((1...limit).contains(lanes.count), .capacity(lanes.count, limit: limit))
            unsafe withUnsafeMutableBytes(of: &plane.lanes) { held in lanes.withUnsafeBytes { stated in unsafe held.copyMemory(from: stated) } }
            unsafe plane.texture = try library.opaque(texture)
            unsafe plane.lane_count = isWhole ? 0 : UInt32(lanes.count)
            return unsafe plane
        }
    }

    @MemberwiseInit(.public) public struct Window: Sendable {
        public var planes: [Plane] = []
        public var rows: (any MTLTexture)? = nil
        public var rowMask: UInt64 = MaterialMaps.allRows
        public var first: metal_grid_origin = .init()
        public var reduction: UInt32 = 1

        @unsafe fileprivate func record(in library: MaterialLibrary, arena: Arena) throws(RenderingError) -> UnsafePointer<material_window> {
            let stated = try unsafe planes.map { plane throws(RenderingError) in try unsafe plane.record(in: library) }
            var window = unsafe material_window()
            unsafe window.planes = arena.buffer(stated)
            unsafe window.plane_count = stated.count
            unsafe window.rows = try rows.map(library.opaque)
            unsafe window.row_mask = rows == nil ? 0 : rowMask
            unsafe window.first = first
            unsafe window.reduction = reduction
            return unsafe arena.copy(CollectionOfOne(window))
        }
    }

    @MemberwiseInit(.public) public struct Instance: Sendable {
        public var textures: [(any MTLTexture)?] = []
        public var object: UInt32 = 0
        public var instance: UInt32 = 0
        public var face: UInt32 = 0

        @unsafe func record(in library: MaterialLibrary, arena: Arena) throws(RenderingError) -> material_instance {
            let held = try unsafe textures.map { texture throws(RenderingError) in try unsafe texture.map(library.opaque) }
            var record = unsafe material_instance()
            unsafe record.textures = arena.buffer(held)
            unsafe record.texture_count = held.count
            unsafe (record.object, record.instance, record.face) = (object, instance, face)
            return unsafe record
        }
    }

    @safe final class Signal: Sendable {
        private let stopped = unsafe UnsafeMutablePointer<Atomic<UInt32>>.allocate(capacity: 1)

        init() { unsafe stopped.initialize(to: Atomic(0)) }

        func stop() { unsafe stopped.pointee.store(1, ordering: .relaxed) }

        @unsafe var address: UnsafePointer<UInt32> { unsafe UnsafeRawPointer(stopped).assumingMemoryBound(to: UInt32.self) }

        static func stopping<Value>(_ work: (UnsafePointer<UInt32>) throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
            try RenderingError.checkCancellation()
            let signal = Signal()
            return try await withTaskCancellationHandler { () async throws(RenderingError) in try unsafe work(signal.address) } onCancel: { signal.stop() }
        }

        deinit {
            unsafe stopped.deinitialize(count: 1)
            unsafe stopped.deallocate()
        }
    }

    private let library: MaterialLibrary
    private let handle: material_bake
    private let turns = AsyncLock()
    public let domain: MaterialProgram.Domain

    public init(
        _ program: MaterialProgram, over domain: MaterialProgram.Domain, as instance: Instance? = nil, in environment: MaterialProgram.Environment? = nil, memory: Float = 0,
        pace: scheduling_pace = scheduling_pace_shared
    ) throws(RenderingError) {
        let library = program.library
        let arena = Arena()
        defer { withExtendedLifetime((program, domain, instance, environment, arena)) {} }
        let given = try unsafe arena.stored(instance.map { instance throws(RenderingError) in try unsafe instance.record(in: library, arena: arena) })
        let surroundings = try unsafe arena.stored(environment.map { environment throws(RenderingError) in try unsafe environment.record(in: library, arena: arena) })
        let grid = try unsafe arena.copy(CollectionOfOne(domain.record(in: library)))
        (self.library, self.domain) = (library, domain)
        unsafe handle = try library.runtime.made { bake, error in unsafe library.runtime.bake_create(program.handle, given, grid, surroundings, memory, pace, bake, error) }
    }

    deinit { withExtendedLifetime(library) { unsafe library.runtime.bake_destroy(handle) } }

    // --- [PLANNING]

    public var cost: material_cost { withExtendedLifetime(self) { unsafe library.runtime.bake_cost_read(handle) } }

    @concurrent public func edit(to program: MaterialProgram, as instance: Instance? = nil) async throws(RenderingError) {
        try library.require(program.library)
        try await turns.withLock { () throws(RenderingError) in
            let arena = Arena()
            defer { withExtendedLifetime((self, program, instance, arena)) {} }
            let given = try unsafe arena.stored(instance.map { instance throws(RenderingError) in try unsafe instance.record(in: library, arena: arena) })
            try unsafe library.runtime.settled { error in unsafe library.runtime.bake_edit(handle, program.handle, given, error) }
        }
    }

    // --- [WRITING]

    @concurrent public func measure(of rowMask: UInt64 = 0, progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) -> material_measure {
        var measure = material_measure()
        try await advance(reporting: progress) { parts, cancelled, share throws(RenderingError) in
            try unsafe library.runtime.settled { error in unsafe library.runtime.bake_measure(handle, rowMask, parts, cancelled, share, &measure, error) }
        }
        return measure
    }

    @concurrent public func write(_ window: Window, progress: (@Sendable (Double) async -> Void)? = nil) async throws(RenderingError) {
        let arena = Arena()
        defer { withExtendedLifetime((window, arena)) {} }
        let record = try unsafe window.record(in: library, arena: arena)
        try await advance(reporting: progress) { parts, cancelled, share throws(RenderingError) in
            try unsafe library.runtime.settled { error in unsafe library.runtime.bake_write(handle, record, nil, parts, cancelled, share, error) }
        }
    }

    public func encode(_ window: Window, into commands: any MTLCommandBuffer) throws(RenderingError) {
        try RenderingError.require(commands.device === library.device, .sameDevice)
        let arena = Arena()
        defer { withExtendedLifetime((self, window, arena, commands)) {} }
        let record = try unsafe window.record(in: library, arena: arena)
        try unsafe library.runtime.settled { error in
            unsafe library.runtime.bake_write(handle, record, Unmanaged.passUnretained(commands as AnyObject).toOpaque(), 0, nil, nil, error)
        }
    }

    @concurrent public func maps(
        of rowMask: UInt64 = MaterialMaps.allRows, storage: MTLStorageMode = .private, progress: (@Sendable (Double) async -> Void)? = nil
    ) async throws(RenderingError) -> MaterialMaps {
        let measure = try await measure(of: rowMask)
        let extent = SIMD2(Float(domain.width), Float(domain.height)) * domain.placement.texel
        switch measure.varying & rowMask {
        case 0: return MaterialMaps(uniform: measure.least, extent: extent)
        case let varying:
            let descriptor = MTLTextureDescriptor()
            descriptor.textureType = .type2DArray
            descriptor.pixelFormat = .rgba32Float
            (descriptor.width, descriptor.height, descriptor.arrayLength) = (domain.width, domain.height, varying.nonzeroBitCount)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = storage
            let rows = try library.device.texture(descriptor)
            try await write(Window(rows: rows, rowMask: varying), progress: progress)
            return MaterialMaps(rows: rows, texel: domain.placement.texel, rowMask: varying, uniform: measure.least)
        }
    }

    private func advance(
        reporting progress: (@Sendable (Double) async -> Void)?, _ step: (UInt32, UnsafePointer<UInt32>, UnsafeMutablePointer<Double>) throws(RenderingError) -> Void
    ) async throws(RenderingError) {
        func next() async throws(RenderingError) -> Double? {
            var share = 0.0
            try await Signal.stopping { signal throws(RenderingError) in try unsafe step(progress == nil ? 0 : 1, signal, &share) }
            await progress?(share)
            return share < 1 ? share : nil
        }
        try await turns.withLock { () async throws(RenderingError) in while let _ = try await next() {} }
    }
}
