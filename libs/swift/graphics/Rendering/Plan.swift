internal import Algorithms
internal import Containers
@unsafe @preconcurrency public import Metal
public import SchedulingLayout
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension Pass {
    @safe public struct Plan: Sendable {
        public enum Resource: Sendable {
            case texture(any MTLTexture, version: UInt64? = nil)
            case buffer(any MTLBuffer, offset: Int = 0, version: UInt64? = nil, accesses: [PassResourceUsage]? = nil)
            case bytes([UInt8], version: UInt64? = nil, accesses: [PassResourceUsage]? = nil)

            public static func array<Element: BitwiseCopyable>(_ values: [Element], version: UInt64? = nil, accesses: [PassResourceUsage]? = nil) -> Self {
                values.withUnsafeBytes { bytes in unsafe .bytes(Array(bytes), version: version, accesses: accesses) }
            }

            public var texture: (any MTLTexture)? {
                switch self {
                case .texture(let texture, _): texture
                case .buffer, .bytes: nil
                }
            }

            public var buffer: (any MTLBuffer)? { placement?.buffer }

            fileprivate var placement: (buffer: any MTLBuffer, offset: Int, accesses: [PassResourceUsage]?)? {
                switch self {
                case .buffer(let buffer, let offset, _, let accesses): (buffer, offset, accesses)
                case .texture, .bytes: nil
                }
            }

            fileprivate var allocation: (any MTLResource)? {
                switch self {
                case .texture(let texture, _): texture
                case .buffer(let buffer, _, _, _): buffer
                case .bytes: nil
                }
            }

            fileprivate init?(_ allocation: any MTLAllocation) {
                switch allocation {
                case let texture as any MTLTexture: self = .texture(texture)
                case let buffer as any MTLBuffer: self = .buffer(buffer)
                default: return nil
                }
            }

            fileprivate var version: UInt64? {
                switch self {
                case .texture(_, let version), .buffer(_, _, let version, _), .bytes(_, let version, _): version
                }
            }
        }

        public struct Results: Sendable {
            fileprivate let resources: [UInt32: Resource]

            public subscript(role: some RawRepresentable<UInt32>) -> Resource? { resources[role.rawValue] }
        }

        public final class Stream: Sendable {
            fileprivate struct Pair: Sendable {
                struct Place: Sendable {
                    let role: UInt32
                    let content: PlanContent
                    let identity: UInt64
                    let resource: Resource
                    var isWritten = false
                }

                var places: [Place?] = [nil, nil]
                var current: Int?

                var held: Place? { current.flatMap { places[$0] }.flatMap { $0.isWritten ? $0 : nil } }
                var next: Int { 1 - (current ?? 0) }

                func holds(_ stated: PlanStatement.Resource) -> Bool { held.map { $0.identity == stated.identity && $0.content.serves(stated.content) } ?? false }

                func place(for stated: PlanStatement.Resource, at index: Int, reusing given: Resource? = nil, on device: any MTLDevice) throws(RenderingError) -> Place {
                    let known = places[index].flatMap { $0.content == stated.content ? $0 : nil }
                    let (resource, isWritten) =
                        switch (known, given) {
                        case (let known?, _): (known.resource, known.isWritten)
                        case (nil, let given?): (given, true)
                        case (nil, nil): (try stated.content.made(on: device, label: String(stated.role)), false)
                        }
                    return Place(role: stated.role, content: stated.content, identity: stated.identity, resource: resource, isWritten: isWritten)
                }

                func advanced(for stated: PlanStatement.Resource, on device: any MTLDevice) throws(RenderingError) -> Self {
                    var pair = self
                    pair.places[next] = try place(for: stated, at: next, on: device)
                    pair.places[next]?.isWritten = true
                    pair.current = next
                    return pair
                }

                func standing(at step: Int?) -> Self {
                    var pair = self
                    pair.current = step.map { step in step == 0 ? nil : step % 2 } ?? current
                    return pair
                }
            }

            private let kept = Mutex<(revision: UInt64, pairs: [UInt32: Pair])>((0, [:]))

            public init() {}

            public var allocations: [any MTLAllocation] { kept.withLock { kept in kept.pairs.sorted { $0.key < $1.key }.flatMap { $1.places.compactMap { $0?.resource.allocation } } } }

            public func states(of role: some RawRepresentable<UInt32>, at step: Int? = nil) -> (before: Resource?, current: Resource?) {
                let pair = kept.withLock { kept in kept.pairs.values.first { pair in pair.places.contains { $0?.role == role.rawValue } } }
                let current = step.map { ($0 + 1) % 2 } ?? pair?.current
                return (step == 0 ? nil : current.flatMap { pair?.places[1 - $0]?.resource }, current.flatMap { pair?.places[$0]?.resource })
            }

            public func removeAll() { kept.withLock { $0.pairs = [:] } }

            public func allocate(_ plan: Plan, on device: any MTLDevice, reusing allocations: [any MTLAllocation] = []) throws(RenderingError) {
                let stated = try plan.stated(following: [:]).resources.filter { $0.source == .next }
                try kept.withLock { kept throws(RenderingError) in
                    kept.pairs = try stated.reduce(into: Result<[UInt32: Pair], RenderingError>.success(kept.pairs)) { pairs, next in
                        pairs = pairs.flatMap { pairs in
                            Result { () throws(RenderingError) in
                                var pair = pairs[next.pair] ?? Pair()
                                let given = allocations.compactMap(Resource.init).filter { $0.allocation?.label == String(next.role) && next.content.matches($0) }
                                pair.places = try pair.places.indices.map { index throws(RenderingError) in
                                    try pair.place(for: next, at: index, reusing: given.count == 2 ? given[index] : nil, on: device)
                                }
                                return pairs.merging([next.pair: pair]) { _, allocated in allocated }
                            }
                        }
                    }.get()
                }
            }

            fileprivate func pairs(in revision: UInt64) -> [UInt32: Pair] { kept.withLock { kept in kept.revision == revision ? kept.pairs : kept.pairs.mapValues { $0.standing(at: 0) } } }

            fileprivate func keep(_ pairs: [UInt32: Pair], in revision: UInt64) { kept.withLock { $0 = (revision, pairs) } }
        }

        let stream: Stream?
        fileprivate let step: Int?
        fileprivate let size: SIMD2<Int>
        fileprivate let reading: [UInt32: Resource]
        fileprivate let writing: [UInt32: Resource]
        fileprivate let making: Set<UInt32>
        fileprivate let library: Library?
        fileprivate let reaching: [any MTLAllocation]
        private let ask: @Sendable (UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int

        @safe public init<Role: RawRepresentable<UInt32> & Hashable>(
            size: SIMD2<Int>? = nil, reading: [Role: Resource?] = [:], writing: [Role: Resource] = [:], making: Set<Role> = [], stream: Stream? = nil, step: Int? = nil, library: Library? = nil,
            reaching: [any MTLAllocation] = [], asking ask: @escaping @Sendable (UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int
        ) {
            let read = Dictionary(uniqueKeysWithValues: reading.compactMap { role, resource in resource.map { (role.rawValue, $0) } })
            let written = Dictionary(uniqueKeysWithValues: writing.map { ($0.rawValue, $1) })
            let picture = [written, read].firstNonNil { bound in bound.filter { $1.texture != nil }.min { $0.key < $1.key }?.value.texture }
            self.size = size ?? picture.map { SIMD2($0.width, $0.height) } ?? .zero
            (self.reading, self.writing, self.making) = (read, written, Set(making.map(\.rawValue)))
            (self.stream, self.step, self.library, self.reaching) = (stream, step, library, reaching)
            unsafe self.ask = unsafe ask
        }

        @safe public init<Record: BitwiseCopyable & Sendable, Role: RawRepresentable<UInt32> & Hashable>(
            _ planner: @escaping @Sendable (UnsafePointer<Record>, UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int,
            _ record: Record, size: SIMD2<Int>? = nil, reading: [Role: Resource?] = [:], writing: [Role: Resource] = [:], making: Set<Role> = [], stream: Stream? = nil, step: Int? = nil,
            library: Library? = nil, reaching: [any MTLAllocation] = []
        ) {
            self.init(size: size, reading: reading, writing: writing, making: making, stream: stream, step: step, library: library, reaching: reaching) { request, storage, bytes, refusal in
                withUnsafePointer(to: record) { record in unsafe planner(record, request, storage, bytes, refusal) }
            }
        }

        fileprivate func stated(following pairs: [UInt32: Stream.Pair]) throws(RenderingError) -> PlanStatement {
            var request = scheduling_request(
                width: UInt32(clamping: size.x), height: UInt32(clamping: size.y), kept: pairs.filter { $1.held != nil }.keys.bits, held: reading.keys.bits, wanted: making.union(writing.keys).bits)
            let first = try unsafe PlanStorage().answered(request, by: ask).statement
            let lost = first.resources.filter { stated in stated.source == .previous && pairs[stated.pair]?.holds(stated) != true }.map(\.pair).bits
            switch lost {
            case 0: return first
            default:
                request.kept &= ~lost
                return try unsafe PlanStorage().answered(request, by: ask).statement
            }
        }
    }
}

// --- [KEPT]

struct PlanChanges: Sendable {
    fileprivate var streams: [ObjectIdentifier: (stream: Pass.Plan.Stream, pairs: [UInt32: Pass.Plan.Stream.Pair])] = [:]
    fileprivate var prepared: [PreparedResources.Key: Pass.Plan.Resource] = [:]

    func commit(in history: FrameHistory) {
        streams.values.forEach { changed in changed.stream.keep(changed.pairs, in: history.revision) }
        history.prepared.begin(prepared)
    }

    func finish(in history: FrameHistory) { history.prepared.finish(prepared) }
}

final class PreparedResources: Sendable {
    struct Key: Hashable, Sendable {
        let identity: UInt64
        let versions: [UInt64]
    }

    private static let finished = Mutex<[ObjectIdentifier: BoundedCache<Key, Pass.Plan.Resource>]>([:])

    private let device: ObjectIdentifier
    private let bytes: Int
    private let running = Mutex<[Key: Pass.Plan.Resource]>([:])

    init(device: any MTLDevice) {
        self.device = ObjectIdentifier(device)
        bytes = Int(clamping: device.recommendedMaxWorkingSetSize / 8)
    }

    fileprivate subscript(key: Key) -> Pass.Plan.Resource? { running.withLock { $0[key] } ?? Self.finished.withLock { [device] in $0[device]?[key] } }

    fileprivate func begin(_ made: [Key: Pass.Plan.Resource]) { running.withLock { $0.merge(made) { _, made in made } } }

    fileprivate func finish(_ made: [Key: Pass.Plan.Resource]) {
        Self.finished.withLock { [device, bytes] in
            var held = $0[device] ?? BoundedCache(costLimit: bytes) { _, resource in (resource.allocation?.allocatedSize ?? 0, false) }
            made.forEach { key, resource in held.insert(resource, forKey: key) }
            $0[device] = held
        }
        running.withLock { running in made.keys.forEach { running[$0] = nil } }
    }

    func cancel() { running.withLock { $0 = [:] } }

    func removeAll() { Self.finished.withLock { [device] in $0[device] = nil } }
}

// --- [LOWERING] ------------------------------------------------------------------------

extension PassGraph {
    @discardableResult public mutating func encode(_ plan: Pass.Plan) throws(RenderingError) -> Pass.Plan.Results {
        let (passes, results) = try slot.transients.passes(of: plan, changing: &plans, history: history)
        try encode(passes)
        return results
    }
}

extension TransientPool {
    mutating func passes(of plan: Pass.Plan, changing changes: inout PlanChanges, history: FrameHistory) throws(RenderingError) -> (passes: [Pass], results: Pass.Plan.Results) {
        let pairs = plan.stream.map { stream in changes.streams[ObjectIdentifier(stream)]?.pairs ?? stream.pairs(in: history.revision) }?.mapValues { $0.standing(at: plan.step) } ?? [:]
        let (passes, resources, kept) = try lower(plan.stated(following: pairs), of: plan, following: pairs, changing: &changes, history: history)
        plan.stream.map { stream in changes.streams[ObjectIdentifier(stream)] = (stream, kept) }
        return (passes, Pass.Plan.Results(resources: resources))
    }

    private mutating func lower(
        _ stated: PlanStatement, of plan: Pass.Plan, filling filled: [UInt32: Pass.Plan.Resource] = [:], following pairs: [UInt32: Pass.Plan.Stream.Pair], changing changes: inout PlanChanges,
        history: FrameHistory
    ) throws(RenderingError) -> (passes: [Pass], resources: [UInt32: Pass.Plan.Resource], pairs: [UInt32: Pass.Plan.Stream.Pair]) {
        let uses = stated.uses
        var kept = pairs
        var preparing: [Pass] = []
        var places = try zip(stated.resources, uses).map { resource, use throws(RenderingError) -> Pass.Plan.Resource? in
            switch (use.first, resource.source) {
            case (nil, _), (_, .scratch): return nil
            case (_, .previous): return pairs[resource.pair]?.held?.resource
            case (_, .prepared):
                let (prepared, passes) = try prepare(resource, of: plan, changing: &changes, history: history)
                preparing += passes
                return prepared
            case (_, .next) where plan.stream != nil:
                let pair = kept[resource.pair] ?? Pass.Plan.Stream.Pair().standing(at: plan.step)
                let next = use.isWritten ? try pair.advanced(for: resource, on: device) : pair
                kept[resource.pair] = next
                return next.held?.resource
            case (_, .next), (_, .caller):
                let needsContent = use.needsContent && !resource.isZeroed
                let bound =
                    switch (needsContent, use.isWritten) {
                    case (false, _): [filled, plan.writing]
                    case (true, true): [filled, plan.writing, plan.reading]
                    case (true, false): [filled, plan.reading, plan.writing]
                    }
                switch bound.firstNonNil({ $0[resource.role] }) {
                case .bytes(let bytes, let version, let accesses)?:
                    try RenderingError.require(!use.isWritten && resource.content.kind == .buffer && bytes.count >= resource.content.bytes, .matchingExtent)
                    return .buffer(try buffer(copying: bytes), version: version, accesses: accesses)
                case let given?:
                    try RenderingError.require(resource.content.fits(given, isWritten: use.isWritten), .matchingExtent)
                    return given
                case nil where resource.source == .next && !plan.making.contains(resource.role): return nil
                case nil:
                    try RenderingError.require(use.isWritten, .requiredInput)
                    return try resource.content.made(on: device)
                }
            }
        }
        let isLent = zip(stated.resources, places).map { resource, place in place == nil && resource.source != .previous }
        let passes = try stated.groups.enumerated().map { number, group throws(RenderingError) in
            let entering = stated.resources.indices.filter { uses[$0].first?.group == number }
            _ = try entering.filter { isLent[$0] }.map { index throws(RenderingError) in
                places[index] = try lend(stated.resources[index].content, uses[index].usage, storage: uses[index].staysInTile ? .memoryless : .private)
            }
            let clears = entering.filter { stated.resources[$0].isZeroed }.compactMap { index in
                places[index]?.placement.map { placed in Pass.fill(placed.buffer, range: placed.offset..<(placed.offset + stated.resources[index].content.bytes), value: 0) }
            }
            let isEnding = isLent.indices.map { index in isLent[index] && uses[index].last == number }
            let pass = try pass(running: group, of: plan, in: places, isEnding: isEnding)
            zip(places, isEnding).forEach { place, isEnding in (isEnding ? place?.allocation : nil).map { giveBack($0) } }
            return clears + [pass]
        }
        let supplied = zip(stated.resources, places).filter { $0.0.source == .caller }.map { ($0.role, $1) }
        let following = zip(zip(stated.resources, places), isLent).filter { next, isLent in next.0.source == .next && !isLent }.map(\.0)
        let copies = following.filter { next, _ in !supplied.contains { $0.0 == next.role } }.compactMap { next, place in
            place.flatMap { source in plan.writing[next.role].flatMap { target in Pass.copy(from: source, to: target, bytes: next.content.bytes) } }
        }
        let resources = (supplied + following.map { ($0.role, $1) }).compactMap { role, place in place.map { (role, $0) } }
        return (preparing + passes.flatMap(\.self) + copies, Dictionary(resources) { first, _ in first }, kept)
    }

    private mutating func prepare(
        _ resource: PlanStatement.Resource, of plan: Pass.Plan, changing changes: inout PlanChanges, history: FrameHistory
    ) throws(RenderingError) -> (Pass.Plan.Resource, [Pass]) {
        let making =
            switch resource.made {
            case let making?: making
            case nil: throw RenderingError.unmet(.requiredInput)
            }
        let versions = making.resources.filter { $0.source == .caller && $0.role != resource.role }.map { plan.reading[$0.role]?.version }
        let key = versions.contains(nil) ? nil : PreparedResources.Key(identity: resource.identity, versions: versions.compactMap(\.self))
        switch key.flatMap({ changes.prepared[$0] ?? history.prepared[$0] }) {
        case let held?: return (held, [])
        case nil:
            let made = key == nil ? try lend(resource.content, .kept, storage: .private) : try resource.content.made(on: device)
            let passes = try lower(making, of: plan, filling: [resource.role: made], following: [:], changing: &changes, history: history).passes
            key.map { changes.prepared[$0] = made }
            return (made, passes)
        }
    }

    private mutating func lend(_ content: PlanContent, _ usage: MTLTextureUsage, storage: MTLStorageMode) throws(RenderingError) -> Pass.Plan.Resource {
        switch content.kind {
        case .buffer: return .buffer(try buffer(length: content.bytes, label: nil), accesses: [])
        case .plane, .planes, .volume:
            try RenderingError.require(content.format != .invalid, .pixelFormat(.invalid))
            return .texture(try texture(content.descriptor(usage, storage: storage), label: nil))
        }
    }

    private mutating func texture(_ part: PlanStatement.Part?, in places: [Pass.Plan.Resource?]) throws(RenderingError) -> (any MTLTexture)? {
        switch part.map({ part in (part, places.at(part.place)?.texture) }) {
        case (let part, let whole?)? where part.level != 0 || part.plane != 0: try view(of: whole, level: part.level, plane: part.plane)
        case (_, let whole)?: whole
        case nil: nil
        }
    }

    // --- [PASSES]

    private mutating func pass(running group: [PlanStatement.Step], of plan: Pass.Plan, in places: [Pass.Plan.Resource?], isEnding: [Bool]) throws(RenderingError) -> Pass {
        switch group[0].draw {
        case let draw?:
            let commands = try group.map { step throws(RenderingError) in
                var command = try command(step, step.draw ?? draw, of: plan, in: places)
                command.allowsSpareArguments = true
                return command
            }
            var pass = Pass.render(descriptor: draw.descriptor(in: places, isEnding: isEnding), label: group[0].function) { commands }
            pass.weight = group.reduce(0) { total, step in total + step.weight }
            return pass
        case nil:
            let step = group[0]
            let origin: [Pass.Binding: Pass.Argument] = step.origin == .zero ? [:] : [.buffer(Int(grid_origin_slot)): .value(step.origin)]
            var pass = Pass(
                step.function, bindings: try arguments(of: step, at: .main, in: places, reaching: plan.reaching).merging(origin) { _, origin in origin }, library: plan.library, constants: step.constants, linkage: step.linkage,
                grid: try step.grid(in: places))
            (pass.allowsSpareArguments, pass.weight) = (true, step.weight)
            return pass
        }
    }

    private mutating func command(_ step: PlanStatement.Step, _ draw: PlanStatement.Draw, of plan: Pass.Plan, in places: [Pass.Plan.Resource?]) throws(RenderingError) -> Pass.RenderCommand {
        let state = RenderState(depthStencil: try draw.depth.map { depth throws(RenderingError) in try device.depthStencilState(draw.compare, writes: depth.access != .read) })
        let (blends, masks) = (draw.colors.map(\.blend), draw.colors.map { $0.access == .read ? [] : MTLColorWriteMask.all })
        let (inputs, outputs) = (try arguments(of: step, at: .vertex, in: places, reaching: plan.reaching), try arguments(of: step, at: .main, in: places, reaching: plan.reaching))
        let counted = step.counted.flatMap { counted in places.at(counted.place)?.placement.map { ($0.buffer, $0.offset + counted.offset) } }
        switch draw.primitive.type {
        case let primitive?:
            let shape =
                counted.map { buffer, offset in .indirect(primitive, arguments: buffer, offset: offset) }
                ?? Pass.Draw.primitives(primitive, vertexCount: step.grid.width, vertexStart: Int(step.origin.x), instances: step.grid.height, baseInstance: Int(step.origin.y))
            return .draw(
                .functions(vertex: draw.vertex, fragment: step.function, library: plan.library, constants: step.constants, linkage: step.linkage, blendModes: blends, writeMasks: masks), shape,
                vertexBindings: inputs, fragmentBindings: outputs, state: state)
        case nil:
            let shape = counted.map { buffer, offset in .indirect(arguments: buffer, offset: offset) } ?? Pass.MeshGrid.threadgroups(step.grid)
            return .mesh(
                .mesh(draw.vertex, object: draw.object, fragment: step.function, library: plan.library, constants: step.constants, linkage: step.linkage, blendModes: blends, writeMasks: masks), shape,
                meshThreads: draw.object == nil ? step.group : nil, objectThreads: draw.object == nil ? nil : step.group, objectBindings: try arguments(of: step, at: .object, in: places, reaching: plan.reaching),
                meshBindings: inputs, fragmentBindings: outputs, state: state)
        }
    }

    private mutating func arguments(
        of step: PlanStatement.Step, at stage: scheduling_stage, in places: [Pass.Plan.Resource?], reaching: [any MTLAllocation]
    ) throws(RenderingError) -> [Pass.Binding: Pass.Argument] {
        let stated = step.arguments.filter { $0.stage == stage }
        let handles = try stated.compactMap { argument in argument.handle.map { (argument, $0.part, $0.offset) } }.map { argument, part, offset throws(RenderingError) in
            (slot: argument.slot, access: argument.access, texture: try texture(part, in: places), offset: offset)
        }
        let bindings = try stated.map { argument throws(RenderingError) -> (Pass.Binding, Pass.Argument)? in
            let slot = argument.slot
            switch argument.value {
            case .texture(let part): return (.texture(slot), .texture(try texture(part, in: places)))
            case .buffer(let place, let offset): return place.flatMap { places.at($0)?.placement }.map { (.buffer(slot), .buffer($0.buffer, offset: $0.offset + offset, accesses: $0.accesses)) }
            case .memory(let bytes): return (.threadgroupMemory(slot), .threadgroupMemory(bytes))
            case .handle: return nil
            case .record(let bytes):
                let named = handles.filter { $0.slot == slot }
                try RenderingError.require(named.allSatisfy { $0.offset <= bytes.count - MemoryLayout<MTLResourceID>.size }, .region)
                let record = named.reduce(into: bytes) { record, handle in
                    withUnsafeBytes(of: handle.texture?.gpuResourceID ?? MTLResourceID()) { id in unsafe record.replaceSubrange(handle.offset..<(handle.offset + id.count), with: id) }
                }
                let read = named.compactMap { handle in handle.texture.map { PassResourceUsage(resource: $0, access: handle.access.staged) } }
                return (.buffer(slot), .bytes(record, accesses: read + reaching.map { allocation in PassResourceUsage(resource: allocation, access: scheduling_access.read.staged) }))
            }
        }
        return Dictionary(bindings.compactMap(\.self)) { _, last in last }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTENT]

extension PlanContent {
    fileprivate func made(on device: any MTLDevice, label: String? = nil) throws(RenderingError) -> Pass.Plan.Resource {
        switch kind {
        case .buffer: return .buffer(try device.buffer(of: UInt8.self, count: bytes, options: .storageModeShared, label: label), accesses: [])
        case .plane, .planes, .volume:
            try RenderingError.require(format != .invalid, .pixelFormat(.invalid))
            return .texture(try device.texture(descriptor(.kept), label: label))
        }
    }

    fileprivate func matches(_ resource: Pass.Plan.Resource) -> Bool {
        fits(resource, isWritten: true) && resource.texture.map { $0.pixelFormat == format && $0.mipmapLevelCount == levels } ?? (resource.buffer?.length == bytes)
    }

    fileprivate func fits(_ resource: Pass.Plan.Resource, isWritten: Bool) -> Bool {
        switch (kind, resource) {
        case (.buffer, .buffer(let buffer, let offset, _, _)): return 0...buffer.length ~= offset && buffer.length - offset >= bytes
        case (.plane, .texture(let texture, _)), (.planes, .texture(let texture, _)), (.volume, .texture(let texture, _)):
            let isFilled = SIMD3(texture.width, texture.height, max(texture.depth, texture.arrayLength)) == extent.replacing(with: 1, where: extent .== 0) && texture.mipmapLevelCount >= levels
            return texture.textureType == type && (!isWritten || isFilled)
        default: return false
        }
    }
}

extension MTLTextureUsage { fileprivate static let kept: Self = [.shaderRead, .shaderWrite, .renderTarget] }

extension Pass {
    fileprivate static func copy(from source: Plan.Resource, to target: Plan.Resource, bytes: Int) -> Self? {
        switch (source, target) {
        case (.texture(let source, _), .texture(let target, _)): .copy(from: source, to: target)
        case (.buffer(let source, let start, _, _), .buffer(let target, let offset, _, _)): .copy(from: source, to: target, size: bytes, sourceOffset: start, targetOffset: offset)
        default: nil
        }
    }
}

// --- [STEPS]

extension [Pass.Plan.Resource?] { fileprivate func at(_ place: Int) -> Pass.Plan.Resource? { indices.contains(place) ? self[place] : nil } }

extension Sequence<UInt32> { fileprivate var bits: UInt64 { reduce(0) { bits, place in bits | 1 << UInt64(place) } } }

extension PlanStatement.Argument {
    fileprivate var handle: (part: PlanStatement.Part?, offset: Int)? {
        switch value {
        case .handle(let part, let offset): (part, offset)
        case .texture, .buffer, .record, .memory: nil
        }
    }
}

extension PlanStatement.Step {
    fileprivate func grid(in places: [Pass.Plan.Resource?]) throws(RenderingError) -> Pass.Grid {
        switch (counted.flatMap { counted in places.at(counted.place)?.placement.map { ($0.buffer, $0.offset + counted.offset) } }, unit) {
        case (nil, .threads): .threads(grid, threadsPerThreadgroup: group)
        case (nil, .groups): .threadgroups(grid, threadsPerThreadgroup: group)
        case (nil, .simdgroups): .cooperative(grid, simdgroups: 1)
        case (let (buffer, offset)?, .threads): .indirect(arguments: buffer, offset: offset)
        case (let (buffer, offset)?, .groups): .indirectThreadgroups(arguments: buffer, offset: offset, threadsPerThreadgroup: group)
        case (_?, .simdgroups): throw .unmet(.parameters)
        }
    }
}

extension PlanStatement.Draw {
    fileprivate func descriptor(in places: [Pass.Plan.Resource?], isEnding: [Bool]) -> sending MTL4RenderPassDescriptor {
        func attach(_ target: PlanStatement.Target, to attachment: MTLRenderPassAttachmentDescriptor?) {
            let texture = places.at(target.part.place)?.texture
            attachment?.texture = texture
            attachment?.level = target.part.level - 1
            attachment?.slice = texture?.textureType == .type3D ? 0 : target.part.plane - 1
            attachment?.depthPlane = texture?.textureType == .type3D ? target.part.plane - 1 : 0
            attachment?.loadAction = target.access == .written ? .clear : .load
            attachment?.storeAction = isEnding[target.part.place] ? .dontCare : .store
        }
        let descriptor = MTL4RenderPassDescriptor()
        colors.enumerated().forEach { index, target in
            attach(target, to: descriptor.colorAttachments[index])
            descriptor.colorAttachments[index]?.clearColor = target.clear
        }
        depth.map { target in
            attach(target, to: descriptor.depthAttachment)
            descriptor.depthAttachment.clearDepth = target.clear.red
        }
        return descriptor
    }
}

extension scheduling_primitive {
    fileprivate var type: MTLPrimitiveType? {
        switch self {
        case .point: .point
        case .line: .line
        case .line_strip: .lineStrip
        case .triangle: .triangle
        case .triangle_strip: .triangleStrip
        case .mesh: nil
        }
    }
}

extension scheduling_access {
    fileprivate var staged: ResourceAccess {
        switch self {
        case .read: .read(stages: .dispatch)
        case .written: .write(stages: .dispatch)
        case .updated: .readWrite(stages: .dispatch)
        }
    }
}
