internal import Algorithms
internal import Containers
internal import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import SchedulingLayout
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RESOURCES]

struct PlanContent: Hashable, Sendable {
    let kind: scheduling_resource_kind
    var format: MTLPixelFormat
    let extent: SIMD3<Int>
    let levels: Int
    let bytes: Int
    private let boxes: [[SIMD3<UInt32>]]

    @unsafe init(_ stated: scheduling_resource) throws(RenderingError) {
        unsafe (kind, levels, bytes) = (stated.kind, max(Int(stated.levels), 1), Int(clamping: stated.bytes))
        format = unsafe MTLPixelFormat(rawValue: UInt(stated.format.rawValue)) ?? .invalid
        let extent = unsafe SIMD3(stated.extent.0, stated.extent.1, stated.extent.2)
        self.extent = SIMD3(Int(extent.x), Int(extent.y), Int(extent.z))
        try RenderingError.require(unsafe stated.region_count == 0 || stated.regions != nil, .region)
        boxes = unsafe listed(stated.regions, stated.region_count).map { box in [SIMD3(box.origin.0, box.origin.1, box.origin.2), SIMD3(box.extent.0, box.extent.1, box.extent.2)] }
        let isInside = boxes.allSatisfy { (box: [SIMD3<UInt32>]) -> Bool in
            let (origin, size) = (box[0], box[1])
            let isSized = all(size .> SIMD3<UInt32>.zero)
            let isStarted = all(origin .<= extent)
            return isSized && isStarted && all(size .<= extent &- origin)
        }
        try RenderingError.require(boxes.isEmpty || kind == .volume && isInside, .region)
    }

    var isSparse: Bool { !boxes.isEmpty }

    private var regions: [scheduling_region] { boxes.map { box in scheduling_region(origin: (box[0].x, box[0].y, box[0].z), extent: (box[1].x, box[1].y, box[1].z)) } }

    private var type: MTLTextureType {
        switch kind {
        case .volume: .type3D
        case .planes: .type2DArray
        case .plane, .buffer: .type2D
        }
    }

    var streamUsage: MTLTextureUsage {
        let layout = format.layout
        let atomics: MTLTextureUsage = layout.supports_atomics ? .shaderAtomic : []
        let stored: MTLTextureUsage = layout.has_depth || layout.has_stencil ? .shaderRead : atomics.union([.shaderRead, .shaderWrite])
        return kind == .volume ? stored : stored.union(.renderTarget)
    }

    func serves(_ stated: Self) -> Bool {
        kind == stated.kind && levels == stated.levels && bytes == stated.bytes && (stated.format == .invalid || format == stated.format) && all((stated.extent .== 0) .| (extent .== stated.extent))
    }

    func matches(_ resource: Pass.Plan.Resource, on device: any MTLDevice) -> Bool {
        let fits = (try? require(resource, on: device, usage: streamUsage.subtracting(.renderTarget))) != nil
        let isWhole: Bool =
            switch resource {
            case .buffer(let buffer, _, _, _, _): buffer.length == max(bytes, 1)
            case .texture(let texture, _): texture.mipmapLevelCount == levels && texture.isSparse != true
            case .bytes, .destination, .expected: false
            }
        return fits && isWhole && !isSparse
    }

    func require(_ resource: Pass.Plan.Resource, on device: any MTLDevice, usage: MTLTextureUsage) throws(RenderingError) {
        try RenderingError.require(RenderingError.require(resource.allocation, or: .unmet(.requiredInput)).device === device, .sameDevice)
        switch (kind, resource) {
        case (.buffer, .buffer): try RenderingError.require(bytes <= (resource.placement?.bytes.count ?? 0), .matchingExtent)
        case (.plane, .texture(let texture, _)), (.planes, .texture(let texture, _)), (.volume, .texture(let texture, _)):
            let actual = SIMD3(texture.width, texture.height, max(texture.depth, texture.arrayLength))
            try RenderingError.require(texture.textureType == type, .textureType(type))
            try RenderingError.require(format == .invalid || texture.pixelFormat == format, .pixelFormat(format))
            try RenderingError.require(texture.sampleCount == 1, .sampleCount(1))
            try RenderingError.require(all((extent .== 0) .| (actual .== extent)) && texture.mipmapLevelCount >= levels, .matchingExtent)
            try RenderingError.require(texture.allows(usage), .textureUsage(usage))
        default: throw .unmet(.matchingExtent)
        }
    }

    func descriptor(_ usage: MTLTextureUsage, storage: MTLStorageMode = .private) throws(RenderingError) -> MTLTextureDescriptor {
        try RenderingError.require(format != .invalid, .pixelFormat(.invalid))
        let descriptor = MTLTextureDescriptor()
        (descriptor.pixelFormat, descriptor.usage, descriptor.storageMode) = (format, usage, storage)
        (descriptor.width, descriptor.height, descriptor.mipmapLevelCount) = (extent.x, extent.y, levels)
        (descriptor.textureType, descriptor.depth, descriptor.arrayLength) = (type, kind == .volume ? extent.z : 1, kind == .planes ? extent.z : 1)
        descriptor.placementSparsePageSize = isSparse ? .size16 : descriptor.placementSparsePageSize
        return descriptor
    }

    func made(on device: any MTLDevice, usage: MTLTextureUsage, options: MTLResourceOptions = .storageModeShared) throws(RenderingError) -> Pass.Plan.Resource {
        switch kind {
        case .buffer: return .buffer(try device.buffer(of: UInt8.self, count: max(bytes, 1), options: options), length: bytes, accesses: [])
        case .plane, .planes, .volume:
            let descriptor = try descriptor(usage)
            let texture = try device.texture(descriptor)
            try (isSparse ? texture : nil).map { texture throws(RenderingError) in try VolumePages.back(texture, over: regions, pageSize: descriptor.placementSparsePageSize) }
            return .texture(texture)
        }
    }
}

@dynamicMemberLookup struct PlanResource: Sendable {
    struct State: Hashable, Sendable {
        let role: UInt32
        let identity: UInt64
        fileprivate(set) var content: PlanContent

        func serves(_ next: Self) -> Bool { role == next.role && identity == next.identity && content.serves(next.content) }
    }

    let source: scheduling_source
    let pair: UInt32
    let isZeroed: Bool
    private(set) var state: State

    subscript<Value>(dynamicMember path: KeyPath<State, Value>) -> Value { state[keyPath: path] }

    @unsafe static func resources(of plan: scheduling_plan, writing: [UInt32: Pass.Plan.Resource] = [:]) throws(RenderingError) -> [Self] {
        try unsafe listed(plan.resources, plan.resource_count).map { stated throws(RenderingError) in
            let state = try unsafe State(role: stated.role, identity: stated.identity, content: PlanContent(stated))
            var resource = unsafe Self(source: stated.source, pair: stated.pair, isZeroed: stated.zeroed != 0, state: state)
            let isOpen = resource.source == .next && resource.content.format == .invalid
            resource.state.content.format = isOpen ? writing[resource.role]?.format ?? .invalid : resource.content.format
            return resource
        }
    }
}

final class VolumePages: Sendable {
    private static let volumes = Mutex(NSMapTable<AnyObject, VolumePages>.weakToStrongObjects())

    let heap: any MTLHeap
    private let operations: Mutex<[MTL4UpdateSparseTextureMappingOperation]>

    private init(heap: any MTLHeap, operations: [MTL4UpdateSparseTextureMappingOperation]) {
        self.heap = heap
        self.operations = Mutex(operations)
    }

    var needsMapping: Bool { !operations.withLock(\.isEmpty) }

    static func back(_ texture: any MTLTexture, over regions: [scheduling_region], pageSize: MTLSparsePageSize) throws(RenderingError) {
        let device = texture.device
        let tile = device.sparseTileSize(textureType: texture.textureType, pixelFormat: texture.pixelFormat, sampleCount: texture.sampleCount, sparsePageSize: pageSize)
        let bytes = device.sparseTileSizeInBytes(sparsePageSize: pageSize)
        try RenderingError.require(tile.nonempty != nil && bytes > 0, .pixelFormat(texture.pixelFormat))
        var rows: [MTL4UpdateSparseTextureMappingOperation] = []
        let count = regions.withUnsafeBufferPointer { boxes in
            withUnsafeMutablePointer(to: &rows) { rows in
                unsafe scheduling_tiles(
                    boxes.baseAddress.unsafelyUnwrapped, boxes.count, tile.width, tile.height, tile.depth,
                    { context, x, y, z, width, offset in
                        let row = MTL4UpdateSparseTextureMappingOperation(mode: .map, textureRegion: MTLRegionMake3D(x, y, z, width, 1, 1), textureLevel: 0, textureSlice: 0, heapOffset: offset)
                        unsafe context.assumingMemoryBound(to: [MTL4UpdateSparseTextureMappingOperation].self).pointee.append(row)
                    }, rows)
            }
        }
        try RenderingError.require(count > 0, .operationFailed(.out_of_memory, nil))
        try RenderingError.require(count <= Int.max / bytes, .capacity(count, limit: Int.max / bytes))
        let descriptor = MTLHeapDescriptor()
        (descriptor.type, descriptor.storageMode, descriptor.maxCompatiblePlacementSparsePageSize, descriptor.size) = (.placement, texture.storageMode, pageSize, count * bytes)
        let pages = Self(heap: try RenderingError.require(device.makeHeap(descriptor: descriptor), or: .unavailable(.heap(bytes: descriptor.size))), operations: rows)
        volumes.withLock { volumes in volumes.setObject(pages, forKey: texture) }
    }

    static func of(_ texture: any MTLTexture) -> VolumePages? { texture.isSparse == true && texture.textureType == .type3D ? volumes.withLock { volumes in volumes.object(forKey: texture) } : nil }

    func map(_ texture: any MTLTexture, on queue: any MTL4CommandQueue) {
        let rows = operations.withLock { rows in exchange(&rows, with: []) }
        (rows.isEmpty ? nil : queue)?.updateMappings(texture: texture, heap: heap, operations: rows)
    }
}

// --- [INTERVALS]

private struct PlanTouches {
    var read: Set<Int> = []
    var written: Set<Int> = []
    let targets: [scheduling_target]
    let hasDepth: Bool

    @unsafe init(_ step: scheduling_pass) {
        let draw = unsafe step.draw?.pointee
        let depth = unsafe draw?.depthTarget
        targets = unsafe Array(listed(draw?.targets, draw?.target_count ?? 0)) + [depth].compactMap(\.self)
        hasDepth = depth != nil
        unsafe listed(step.arguments, step.argument_count).lazy.filter { argument in unsafe argument.resource != 0 }.forEach { argument in
            let index = unsafe Int(argument.resource) - 1
            switch unsafe argument.access {
            case .read: read.insert(index)
            case .written: written.insert(index)
            case .updated:
                read.insert(index)
                written.insert(index)
            }
        }
        read.formUnion(unsafe step.counted > 0 ? [Int(step.counted) - 1] : [])
    }

    func accepts(_ next: Self) -> Bool {
        func follows(_ target: scheduling_target, _ prior: scheduling_target) -> Bool {
            target.resource == prior.resource && (target.resource == 0 || target.access != .written && max(target.level, 1) == max(prior.level, 1) && max(target.plane, 1) == max(prior.plane, 1))
        }
        return !targets.isEmpty && hasDepth == next.hasDepth && next.targets.elementsEqual(targets, by: follows) && written.isDisjoint(with: next.read) && written.isDisjoint(with: next.written)
            && read.isDisjoint(with: next.written)
            && targets.allSatisfy { target in
                let index = Int(target.resource) - 1
                return !read.contains(index) && !written.contains(index) && !next.read.contains(index) && !next.written.contains(index)
            }
    }
}

struct PlanIntervals: Sendable {
    fileprivate struct Group: Sendable {
        var steps: Range<Int>
        var entering: [Int] = []
        var leaving: [Int] = []
    }

    fileprivate struct Use: Sendable {
        let first: Int
        var last: Int
        let firstStep: Int
        var firstWrite: Int?
        var usage: MTLTextureUsage = []
        var needsContent = false
        var readsGiven = false

        var storage: MTLStorageMode { usage == .renderTarget && !needsContent && first == last ? .memoryless : .private }

        func usage(of format: MTLPixelFormat) -> MTLTextureUsage { usage.isSuperset(of: [.shaderRead, .shaderWrite]) && format.layout.supports_atomics ? usage.union(.shaderAtomic) : usage }
    }

    fileprivate private(set) var groups: [Group] = []
    fileprivate private(set) var uses: [Use?]

    @unsafe fileprivate init(_ plan: scheduling_plan, resources: [PlanResource]) {
        uses = Array(repeating: nil, count: resources.count)
        var active: PlanTouches?
        var writes: [UInt32: Int] = [:]
        unsafe listed(plan.passes, plan.pass_count).enumerated().forEach { step, pass in
            let next = unsafe PlanTouches(pass)
            switch groups.indices.last {
            case let index? where active?.accepts(next) == true:
                groups[index].steps = groups[index].steps.lowerBound..<(step + 1)
                active?.read.formUnion(next.read)
                active?.written.formUnion(next.written)
            default:
                groups.append(Group(steps: step..<(step + 1)))
                active = next
            }
            let group = groups.count - 1
            func touch(_ index: Int, reading: Bool, writing: Bool, target: Bool) {
                let resource = resources[index]
                var use = uses[index] ?? Use(first: group, last: group, firstStep: step)
                use.last = group
                use.firstWrite = use.firstWrite ?? (writing ? step : nil)
                use.usage.formUnion(target ? .renderTarget : (reading ? MTLTextureUsage.shaderRead : []).union(writing ? .shaderWrite : []))
                use.needsContent = use.needsContent || (reading && use.firstStep == step && !resource.isZeroed)
                uses[index] = use
                writes[resource.role] = writes[resource.role] ?? (resource.source == .caller && writing ? step : nil)
            }
            next.read.forEach { index in touch(index, reading: true, writing: next.written.contains(index), target: false) }
            next.written.subtracting(next.read).forEach { index in touch(index, reading: false, writing: true, target: false) }
            next.targets.lazy.filter { target in target.resource > 0 }.forEach { target in
                touch(Int(target.resource) - 1, reading: target.access != .written, writing: target.access != .read, target: true)
            }
        }
        uses.indices.forEach { index in
            uses[index].map { use in
                groups[use.first].entering.append(index)
                groups[use.last].leaving.append(index)
                uses[index]?.readsGiven = use.needsContent && use.firstStep <= (writes[resources[index].role] ?? .max)
            }
        }
    }
}

// --- [LOWERING]

@safe private struct DecodedPlan {
    @unsafe let stated: scheduling_plan
    let resources: [PlanResource]
    let intervals: PlanIntervals
    let preparations: [(places: [Int], child: DecodedPlan)]

    init(_ stated: scheduling_plan, _ resources: [PlanResource], in pool: inout TransientPool) throws(RenderingError) {
        unsafe self.stated = stated
        self.resources = resources
        let intervals = unsafe pool.intervals(of: stated, resources: resources)
        self.intervals = intervals
        let native = unsafe listed(stated.resources, stated.resource_count)
        let siblings = unsafe Dictionary(grouping: resources.indices.filter { index in resources[index].source == .prepared }) { index in unsafe native[index].made }
        let needed = unsafe siblings.values.filter { group in group.contains { index in intervals.uses[index] != nil } }.sorted { first, second in first[0] < second[0] }
        preparations = try needed.map { places throws(RenderingError) in
            let child = try unsafe RenderingError.require(native[places[0]].made, or: .unmet(.requiredInput)).pointee
            return try unsafe (places, DecodedPlan(child, PlanResource.resources(of: child), in: &pool))
        }
    }

    func usage(of index: Int) -> MTLTextureUsage? { intervals.uses[index]?.usage(of: resources[index].content.format) }
}

private struct PlanLowering {
    let plan: Pass.Plan
    let library: Pass.Library
    let history: FrameHistory
    var changes: PlanChanges
    var stream: Pass.Plan.Stream.Snapshot?
    private var uploads: [UInt32: Pass.Plan.Resource] = [:]

    init(_ plan: Pass.Plan, changes: PlanChanges, history: FrameHistory, library: Pass.Library) throws(RenderingError) {
        (self.plan, self.history, self.changes, self.library) = (plan, history, changes, plan.library ?? library)
        stream = try plan.stream.map { stream throws(RenderingError) in try changes.bound(stream) }
    }

    var pairs: [UInt32: Pass.Plan.Stream.Pair] { stream?.pairs.mapValues { pair in pair.standing(at: plan.step) } ?? [:] }

    mutating func lower(
        _ decoded: DecodedPlan, filling filled: [UInt32: Pass.Plan.Resource] = [:], in pool: inout TransientPool
    ) throws(RenderingError) -> (passes: [Pass], results: [UInt32: Pass.Plan.Resource]) {
        let (resources, intervals, earlier) = (decoded.resources, decoded.intervals, pairs)
        let steps = unsafe listed(decoded.stated.passes, decoded.stated.pass_count)
        var borrowed: [any MTLResource] = []
        defer { borrowed.forEach { resource in pool.giveBack(resource) } }
        let (preparing, prepared) = try prepare(decoded, borrowing: &borrowed, in: &pool)
        let bindings = try resources.enumerated().map { index, resource throws(RenderingError) -> (place: Pass.Plan.Resource?, copies: [Pass]) in
            let binding: (place: Pass.Plan.Resource?, copies: [Pass]) =
                switch (intervals.uses[index], resource.source) {
                case (nil, _): (nil, [])
                case (_, .prepared): (prepared[index], [])
                case (_, .previous): (try RenderingError.require(earlier[resource.pair]?.content(serving: resource, on: pool.device), or: .unmet(.requiredInput)), [])
                case (let use?, .next) where stream != nil: try advanced(resource, as: use, from: earlier[resource.pair] ?? Pass.Plan.Stream.Pair().standing(at: plan.step), on: pool.device)
                case (let use?, .next) where plan.making.contains(resource.role) || plan.writing[resource.role] != nil: try bound(resource, as: use, filling: filled, in: &pool)
                case (let use?, .caller): try bound(resource, as: use, filling: filled, in: &pool)
                case (let use?, .scratch), (let use?, .next): (try scratch(resource, as: use, on: pool.device), [])
                }
            try binding.place.map { place throws(RenderingError) in try resource.content.require(place, on: pool.device, usage: decoded.usage(of: index) ?? []) }
            return binding
        }
        var places = bindings.map(\.place)
        let isLent = places.map { place in place == nil }
        var lent: [Int: any MTLResource] = [:]
        defer { lent.values.forEach { resource in pool.giveBack(resource) } }
        let passes = try intervals.groups.map { group throws(RenderingError) -> [Pass] in
            let (entering, ending) = (group.entering, group.leaving.filter { index in isLent[index] })
            try entering.filter { index in isLent[index] }.forEach { index throws(RenderingError) in
                let made = try pool.lend(resources[index].content, usage: decoded.usage(of: index) ?? [], storage: intervals.uses[index]?.storage ?? .private)
                (places[index], lent[index]) = (made, made.allocation)
            }
            let clears = try entering.filter { index in resources[index].isZeroed }.map { index throws(RenderingError) in
                try places[index]?.placement.map { place in Pass.fill(place.buffer, range: place.bytes.prefix(resources[index].content.bytes), value: 0) }
            }.compactMap(\.self)
            let pass = try unsafe pass(running: steps[group.steps], in: places, ending: ending, from: &pool)
            ending.compactMap { index in lent.removeValue(forKey: index) }.forEach { resource in pool.giveBack(resource) }
            return clears + [pass]
        }
        let settled = zip(resources, places).compactMap { resource, place in place.map { place in (resource: resource, place: place) } }
        let supplied = Dictionary(settled.filter { entry in entry.resource.source == .caller }.map { entry in (entry.resource.role, entry.place) }) { first, _ in first }
        let kept = try settled.filter { entry in entry.resource.source == .next && supplied[entry.resource.role] == nil }.map {
            resource, place throws(RenderingError) -> (role: UInt32, target: Pass.Plan.Resource, copies: [Pass]) in
            let given = stream == nil ? nil : plan.writing[resource.role]
            let target = try given.map { given throws(RenderingError) in try destination(given, for: resource, usage: .shaderWrite, on: pool.device) } ?? place
            return (resource.role, target, try place.copies(to: target, bytes: resource.content.bytes))
        }
        let ordered: [[Pass]] = [preparing, bindings.flatMap(\.copies), passes.flatMap(\.self), kept.flatMap(\.copies)]
        return (ordered.flatMap(\.self), supplied.merging(kept.map { entry in (entry.role, entry.target) }) { _, last in last })
    }

    private func scratch(_ resource: PlanResource, as use: PlanIntervals.Use, on device: any MTLDevice) throws(RenderingError) -> Pass.Plan.Resource? {
        try RenderingError.require(!use.needsContent, .requiredInput)
        return try resource.content.isSparse ? resource.content.made(on: device, usage: use.usage(of: resource.content.format)) : nil
    }

    private mutating func advanced(
        _ resource: PlanResource, as use: PlanIntervals.Use, from pair: Pass.Plan.Stream.Pair, on device: any MTLDevice
    ) throws(RenderingError) -> (place: Pass.Plan.Resource?, copies: [Pass]) {
        let previous = try use.firstWrite == nil || use.needsContent ? RenderingError.require(pair.content(serving: resource, on: device), or: .unmet(.requiredInput)) : nil
        let next = try use.firstWrite == nil ? nil : stream?.advance(resource, from: pair, on: device)
        let copies = try previous.flatMap { previous in next.map { next in (previous, next) } }.map { previous, next throws(RenderingError) in
            try previous.copies(to: next, bytes: resource.content.bytes)
        }
        return (next ?? previous, copies ?? [])
    }

    private mutating func bound(
        _ resource: PlanResource, as use: PlanIntervals.Use, filling filled: [UInt32: Pass.Plan.Resource], in pool: inout TransientPool
    ) throws(RenderingError) -> (place: Pass.Plan.Resource?, copies: [Pass]) {
        let (role, usage) = (resource.role, use.usage(of: resource.content.format))
        let written = filled[role] ?? plan.writing[role]
        let read = use.readsGiven ? plan.reading[role] ?? plan.writing[role] : written
        switch (use.needsContent, use.firstWrite, written) {
        case (false, nil, _) where !resource.isZeroed: throw .unmet(.requiredInput)
        case (false, _, _): return (try destination(written, for: resource, usage: usage, on: pool.device), [])
        case (true, _, .destination?): throw .unmet(.requiredInput)
        case (true, nil, _): return (try input(read, for: role, in: &pool), [])
        case (true, .some, _):
            let before = try input(read, for: role, in: &pool)
            let target = try written == nil && uploads[role] == nil ? before : destination(written, for: resource, usage: usage, on: pool.device)
            return (target, try before.copies(to: target, bytes: resource.content.bytes))
        }
    }

    private mutating func input(_ given: Pass.Plan.Resource?, for role: UInt32, in pool: inout TransientPool) throws(RenderingError) -> Pass.Plan.Resource {
        switch given {
        case let given? where given.allocation != nil: return given
        case .bytes(let bytes, let version, let accesses)?:
            let upload = try uploads[role].value(orMaking: { () throws(RenderingError) in .buffer(try pool.buffer(copying: bytes), length: bytes.count, version: version, accesses: accesses) })
            uploads[role] = upload
            return upload
        case .some, nil: throw .unmet(.requiredInput)
        }
    }

    private func destination(_ given: Pass.Plan.Resource?, for resource: PlanResource, usage: MTLTextureUsage, on device: any MTLDevice) throws(RenderingError) -> Pass.Plan.Resource {
        var content = resource.content
        switch given {
        case let given? where given.allocation != nil: return given
        case .destination(let format)?:
            try RenderingError.require(content.kind != .buffer && (content.format == .invalid || content.format == format), .pixelFormat(format))
            content.format = format
        case nil: ()
        case .some: throw .unmet(.requiredInput)
        }
        return try content.made(on: device, usage: usage.union(.shaderRead))
    }

    private mutating func prepare(
        _ decoded: DecodedPlan, borrowing borrowed: inout [any MTLResource], in pool: inout TransientPool
    ) throws(RenderingError) -> (passes: [Pass], places: [Int: Pass.Plan.Resource]) {
        let resources = decoded.resources
        let prepared = try decoded.preparations.map { places, child throws(RenderingError) -> (passes: [Pass], places: [(Int, Pass.Plan.Resource)]) in
            let callers = Dictionary(grouping: child.resources.indices.filter { index in child.resources[index].source == .caller }) { index in child.resources[index].role }
            let outputs = places.map { index -> PreparedResources.Key.Output in
                let state = resources[index].state
                let parent = MTLTextureUsage.shaderRead.union(decoded.usage(of: index) ?? [])
                let usage = callers[state.role, default: []].reduce(parent) { usage, place in usage.union(child.intervals.uses[place]?.usage(of: state.content.format) ?? []) }
                return PreparedResources.Key.Output(state: state, usage: usage.rawValue)
            }
            let shape = unsafe child.stated.shape
            let reusable = shape != 0 && plan.reaching.isEmpty
            let inputs = try reusable ? inputs(of: child) : []
            let known = inputs.compactMap(\.self)
            let key =
                reusable && known.count == inputs.count
                ? PreparedResources.Key(bundles: library.bundles, pipelines: library.injected.map(ObjectIdentifier.init), shape: shape, outputs: outputs, inputs: known) : nil
            let ready = key.flatMap { key in changes.prepared[key]?.current(for: key) ?? history.prepared.value(for: key) }?.resources
            let made = try (ready == nil ? outputs : []).map { output throws(RenderingError) -> (UInt32, Pass.Plan.Resource) in
                let (content, usage) = (output.state.content, MTLTextureUsage(rawValue: output.usage))
                let lends = key == nil && !content.isSparse
                let place = try lends ? pool.lend(content, usage: usage, storage: .private) : content.made(on: pool.device, usage: usage, options: .storageModePrivate)
                (lends ? place.allocation : nil).map { allocation in borrowed.append(allocation) }
                return (output.state.role, place)
            }
            let filled = ready ?? Dictionary(uniqueKeysWithValues: made)
            let passes = try ready == nil ? lower(child, filling: filled, in: &pool).passes : []
            (ready == nil ? key : nil).map { key in changes.prepared[key] = PreparedResources.Outputs(filled, for: key, in: plan, library: library) }
            let bound = places.compactMap { index in filled[resources[index].role].map { place in (index, place) } }
            return (passes, bound)
        }
        return (prepared.flatMap(\.passes), Dictionary(uniqueKeysWithValues: prepared.flatMap(\.places)))
    }

    private func inputs(of decoded: DecodedPlan) throws(RenderingError) -> [PreparedResources.Key.Input?] {
        let own = try decoded.resources.indices.filter { index in decoded.intervals.uses[index] != nil }.map { index throws(RenderingError) -> [PreparedResources.Key.Input?] in
            let resource = decoded.resources[index]
            switch resource.source {
            case .next, .previous: return [nil]
            case .caller where decoded.intervals.uses[index]?.readsGiven == true:
                return try [PreparedResources.Key.Input(resource, reading: plan.reading[resource.role] ?? plan.writing[resource.role])]
            case .caller, .scratch, .prepared: return []
            }
        }
        let nested = try decoded.preparations.map { group throws(RenderingError) in try inputs(of: group.child) }
        return own.flatMap(\.self) + nested.flatMap(\.self)
    }

    @unsafe private func pass(
        running group: Slice<UnsafeBufferPointer<scheduling_pass>>, in places: [Pass.Plan.Resource?], ending: [Int], from pool: inout TransientPool
    ) throws(RenderingError) -> Pass {
        let step = unsafe group[group.startIndex]
        let function = unsafe String(cString: step.function)
        let weight = unsafe group.reduce(0.0) { total, step in unsafe total + (step.weight > 0 ? Double(step.weight) : 1) }
        switch unsafe step.draw {
        case let draw?:
            let commands = try unsafe group.map { step throws(RenderingError) in try unsafe command(step, drawing: (step.draw ?? draw).pointee, in: places, from: &pool) }
            return Pass.render(descriptor: unsafe .drawing(draw.pointee, in: places, ending: ending), label: function, weight: weight) { commands }
        case nil:
            let origin = unsafe SIMD3(step.origin.0, step.origin.1, step.origin.2)
            let start: [Pass.Binding: Pass.Argument] = origin == .zero ? [:] : [.buffer(Int(shading_grid_origin_slot)): .value(origin)]
            let bindings = try unsafe arguments(of: step, at: .main, stages: .dispatch, in: places, from: &pool).merging(start) { _, start in start }
            var pass = try unsafe Pass(
                function, bindings: bindings, library: library, constants: constants(step.constants, step.constant_count), linkage: FunctionLinkage(step), grid: Pass.Grid(step, in: places),
                cut: step.cut, weight: weight)
            pass.planned = unsafe planned(step)
            return pass
        }
    }

    @unsafe private func command(_ step: scheduling_pass, drawing draw: scheduling_draw, in places: [Pass.Plan.Resource?], from pool: inout TransientPool) throws(RenderingError) -> Pass.RenderCommand
    {
        let compare = unsafe MTLCompareFunction(rawValue: UInt(draw.comparison.rawValue)) ?? .always
        let depth = unsafe draw.depthTarget
        let state = RenderState(depthStencil: try depth.map { depth throws(RenderingError) in try pool.device.depthStencilState(compare, writes: depth.access != .read) })
        let targets = unsafe listed(draw.targets, draw.target_count).map { target in RenderRequest.Attachment(blend: PipelineBlendMode(target.blend), writeMask: target.access == .read ? [] : .all) }
        let (geometry, object) = unsafe (String(cString: draw.vertex), draw.object.map { name in unsafe String(cString: name) })
        let primitive = unsafe draw.primitive == .mesh ? nil : MTLPrimitiveType(rawValue: UInt(draw.primitive.rawValue))
        let inputs = try unsafe arguments(of: step, at: .vertex, stages: primitive == nil ? .mesh : .vertex, in: places, from: &pool)
        let outputs = try unsafe arguments(of: step, at: .main, stages: .fragment, in: places, from: &pool)
        let (size, origin, threads) = unsafe (MTLSize(step.grid), step.origin, groupSize(of: step))
        let stages: RenderRequest.Stages = primitive == nil ? .mesh(geometry, object: object) : .vertex(geometry)
        let request = unsafe RenderRequest(
            stages, fragment: String(cString: step.function), attachments: targets, constants: constants(step.constants, step.constant_count), linkage: FunctionLinkage(step))
        let counts = try unsafe places.counts(of: step)
        var command: Pass.RenderCommand
        switch primitive {
        case let primitive?:
            let shape =
                counts.map { buffer, offset in Pass.Draw.indirect(primitive, arguments: buffer, offset: offset) }
                ?? .primitives(primitive, vertexCount: size.width, vertexStart: Int(origin.0), instances: size.height, baseInstance: Int(origin.1))
            command = .draw(.request(request, library: library), shape, vertexBindings: inputs, fragmentBindings: outputs, state: state)
        case nil:
            command = .mesh(
                .request(request, library: library), counts.map { buffer, offset in Pass.MeshGrid.indirect(arguments: buffer, offset: offset) } ?? .threadgroups(size),
                meshThreads: object == nil ? threads : nil, objectThreads: object == nil ? nil : threads,
                objectBindings: try unsafe arguments(of: step, at: .object, stages: .object, in: places, from: &pool), meshBindings: inputs, fragmentBindings: outputs, state: state)
        }
        command.planned = unsafe planned(step)
        return command
    }

    @unsafe private func planned(_ step: scheduling_pass) -> Pass.Planned { Pass.Planned(reaching: plan.reaching, upperBound: unsafe step.counted == 0 ? nil : MTLSize(step.grid)) }

    @unsafe private func arguments(
        of step: scheduling_pass, at stage: scheduling_stage, stages: MTLStages, in places: [Pass.Plan.Resource?], from pool: inout TransientPool
    ) throws(RenderingError) -> [Pass.Binding: Pass.Argument] {
        func texture(_ argument: scheduling_argument) throws(RenderingError) -> (any MTLTexture)? {
            let whole = unsafe places.at(argument.resource)?.texture
            try RenderingError.require(unsafe argument.resource == 0 || whole != nil, .requiredInput)
            return try whole.map { whole throws(RenderingError) in
                try unsafe argument.level == 0 && argument.plane == 0 ? whole : pool.view(of: whole, level: Int(argument.level), plane: Int(argument.plane))
            }
        }
        let stated = unsafe listed(step.arguments, step.argument_count).filter { argument in unsafe argument.stage == stage }
        let handles = try unsafe stated.filter { argument in unsafe argument.kind == .handle }.map { handle throws(RenderingError) in
            unsafe (slot: handle.slot, offset: Int(clamping: handle.offset), access: ResourceAccess(handle.access, stages: stages), texture: try texture(handle))
        }
        let bindings = try unsafe stated.map { argument throws(RenderingError) -> (Pass.Binding, Pass.Argument)? in
            let (slot, size) = unsafe (Int(argument.slot), Int(clamping: argument.size))
            switch unsafe argument.kind {
            case .texture: return (.texture(slot), .texture(try unsafe texture(argument)))
            case .buffer where unsafe argument.resource == 0: return nil
            case .buffer:
                let (buffer, bytes, accesses) = try unsafe places.buffer(at: argument.resource, offset: argument.offset, size: size)
                return (.buffer(slot), .buffer(buffer, offset: bytes.lowerBound, length: bytes.count, accesses: accesses))
            case .memory: return (.threadgroupMemory(slot), .threadgroupMemory(size))
            case .handle: return nil
            case .record:
                let bytes = unsafe Array(UnsafeRawBufferPointer(start: argument.bytes, count: argument.bytes == nil ? 0 : size))
                let named = handles.filter { handle in unsafe handle.slot == argument.slot }
                try RenderingError.require(named.allSatisfy { handle in handle.offset <= bytes.count - MemoryLayout<MTLResourceID>.size }, .region)
                let record = named.reduce(into: bytes) { record, handle in
                    withUnsafeBytes(of: handle.texture?.gpuResourceID ?? MTLResourceID()) { id in unsafe record.replaceSubrange(handle.offset..<(handle.offset + id.count), with: id) }
                }
                return (.buffer(slot), .bytes(record, accesses: named.compactMap { handle in handle.texture.map { texture in PassResourceUsage(resource: texture, access: handle.access) } }))
            }
        }
        return Dictionary(bindings.compactMap(\.self)) { _, last in last }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ENCODING]

extension PassGraph {
    @discardableResult public mutating func encode(_ plan: Pass.Plan) throws(RenderingError) -> Pass.Plan.Results {
        let earlier = plans
        do throws(RenderingError) {
            let (passes, results) = try slot.transients.passes(of: plan, changing: &plans, history: history, library: defaultLibrary)
            try encode(passes)
            return results
        } catch {
            plans = earlier
            throw error
        }
    }
}

extension TransientPool {
    mutating func passes(of plan: Pass.Plan, changing changes: inout PlanChanges, history: FrameHistory, library: Pass.Library) throws(RenderingError) -> (passes: [Pass], results: Pass.Plan.Results) {
        try RenderingError.require(
            plan.reading.values.allSatisfy { resource in
                switch resource {
                case .texture, .buffer, .bytes: true
                case .destination, .expected: false
                }
            }, .requiredInput)
        var lowering = try PlanLowering(plan, changes: changes, history: history, library: library)
        var storage = exchange(&planStorage, with: PlanStorage())
        defer { swap(&storage, &planStorage) }
        let (passes, results) = try unsafe plan.asked(using: &storage, following: lowering.pairs, on: device) { stated, resources throws(RenderingError) in
            try lowering.lower(unsafe DecodedPlan(stated, resources, in: &self), in: &self)
        }
        let unwritten = plan.writing.first { role, resource in
            switch (resource, results[role]) {
            case (.expected, _), (.bytes, _), (.destination, nil): true
            case (.destination, .some), (.texture, _), (.buffer, _): false
            }
        }
        try RenderingError.require(unwritten == nil, .requiredInput)
        lowering.stream.map { stream in lowering.changes.keep(stream) }
        changes = lowering.changes
        return (passes, Pass.Plan.Results(resources: results))
    }

    @unsafe fileprivate mutating func intervals(of stated: scheduling_plan, resources: [PlanResource]) -> PlanIntervals {
        let shape = unsafe stated.shape
        return unsafe shape == 0 ? PlanIntervals(stated, resources: resources) : planIntervals.value(forKey: shape) { unsafe PlanIntervals(stated, resources: resources) }
    }

    fileprivate mutating func lend(_ content: PlanContent, usage: MTLTextureUsage, storage: MTLStorageMode) throws(RenderingError) -> Pass.Plan.Resource {
        switch content.kind {
        case .buffer: .buffer(try buffer(length: max(content.bytes, 1), label: nil), length: content.bytes, accesses: [])
        case .plane, .planes, .volume: .texture(try texture(content.descriptor(usage, storage: storage), label: nil))
        }
    }
}

extension Pass.Plan.Resource {
    fileprivate func copies(to target: Self, bytes: Int) throws(RenderingError) -> [Pass] {
        switch try (placement, target.placement) {
        case (let source?, let target?):
            try RenderingError.require(bytes <= source.bytes.count && bytes <= target.bytes.count, .matchingExtent)
            let (start, offset) = (source.bytes.lowerBound, target.bytes.lowerBound)
            return source.buffer === target.buffer && start == offset || bytes == 0 ? [] : [.copy(from: source.buffer, to: target.buffer, size: bytes, sourceOffset: start, targetOffset: offset)]
        case (nil, nil):
            let source = try RenderingError.require(texture, or: .unmet(.matchingExtent))
            let target = try RenderingError.require(target.texture, or: .unmet(.matchingExtent))
            return source === target ? [] : [.copy(from: source, to: target)]
        default: throw .unmet(.matchingExtent)
        }
    }
}

// --- [DECODING]

@unsafe private func listed<Item>(_ first: UnsafePointer<Item>?, _ count: Int) -> UnsafeBufferPointer<Item> { unsafe UnsafeBufferPointer(start: first, count: first == nil ? 0 : count) }

@unsafe private func constants(_ first: UnsafePointer<scheduling_constant>?, _ count: Int) -> [Int: FunctionConstantValue] {
    let entries = unsafe listed(first, count).map { constant in
        (Int(constant.index), FunctionConstantValue(type: MTLDataType(rawValue: UInt(constant.type.rawValue)) ?? MTLDataType.none, bits: constant.value))
    }
    return Dictionary(entries, uniquingKeysWith: { _, last in last })
}

@unsafe private func groupSize(of step: scheduling_pass) -> MTLSize? { unsafe step.group.0 == 0 ? nil : MTLSize((step.group.0, max(step.group.1, 1), max(step.group.2, 1))) }

extension [Pass.Plan.Resource?] {
    fileprivate func at(_ number: UInt32) -> Pass.Plan.Resource? { indices.contains(Int(number) - 1) ? self[Int(number) - 1] : nil }

    fileprivate func buffer(at number: UInt32, offset: UInt64, size: Int) throws(RenderingError) -> (buffer: any MTLBuffer, bytes: Range<Int>, accesses: [PassResourceUsage]?) {
        let resource = at(number)
        let (buffer, whole) = try RenderingError.require(resource?.placement, or: .unmet(.requiredInput))
        try RenderingError.require(offset < UInt64(whole.count), .region)
        let start = whole.lowerBound + Int(offset)
        try RenderingError.require(size <= whole.upperBound - start, .region)
        return (buffer, start..<(size == 0 ? whole.upperBound : start + size), resource?.accesses)
    }

    @unsafe fileprivate func counts(of step: scheduling_pass) throws(RenderingError) -> (buffer: any MTLBuffer, offset: Int)? {
        switch unsafe step.counted {
        case 0: return nil
        case let number:
            let size =
                switch unsafe (step.draw?.pointee.primitive, step.unit) {
                case (.mesh?, _), (nil, .groups): MemoryLayout<MTLDispatchThreadgroupsIndirectArguments>.size
                case (.some, _): MemoryLayout<MTLDrawPrimitivesIndirectArguments>.size
                case (nil, .threads): MemoryLayout<MTLDispatchThreadsIndirectArguments>.size
                case (nil, .simdgroups): throw RenderingError.unmet(.parameters)
                }
            let placed = try unsafe buffer(at: number, offset: step.counted_offset, size: size)
            return (placed.buffer, placed.bytes.lowerBound)
        }
    }
}

extension Pass.Grid {
    @unsafe fileprivate init(_ step: scheduling_pass, in places: [Pass.Plan.Resource?]) throws(RenderingError) {
        let (size, threads) = unsafe (MTLSize(step.grid), groupSize(of: step))
        self =
            switch try unsafe (step.unit, places.counts(of: step)) {
            case (.threads, nil): .threads(size, threadsPerThreadgroup: threads)
            case (.threads, (let buffer, let offset)?): .indirect(arguments: buffer, offset: offset)
            case (.groups, nil): .threadgroups(size, threadsPerThreadgroup: threads)
            case (.groups, (let buffer, let offset)?): .indirectThreadgroups(arguments: buffer, offset: offset, threadsPerThreadgroup: threads)
            case (.simdgroups, nil): .cooperative(size, simdgroups: 1)
            case (.simdgroups, .some): throw .unmet(.parameters)
            }
    }
}

extension MTL4RenderPassDescriptor {
    @unsafe fileprivate static func drawing(_ draw: scheduling_draw, in places: [Pass.Plan.Resource?], ending: [Int]) -> sending MTL4RenderPassDescriptor {
        func attach(_ target: scheduling_target, to attachment: MTLRenderPassAttachmentDescriptor?) {
            let place = Int(target.resource) - 1
            let texture = places.at(target.resource)?.texture
            let (level, plane, isVolume) = (max(Int(target.level), 1) - 1, max(Int(target.plane), 1) - 1, texture?.textureType == .type3D)
            attachment?.texture = texture
            attachment?.level = level
            attachment?.slice = isVolume ? 0 : plane
            attachment?.depthPlane = isVolume ? plane : 0
            attachment?.loadAction = target.access == .written ? .clear : .load
            attachment?.storeAction = ending.contains(place) ? .dontCare : .store
        }
        let descriptor = MTL4RenderPassDescriptor()
        unsafe listed(draw.targets, draw.target_count).enumerated().forEach { index, target in
            attach(target, to: descriptor.colorAttachments[index])
            descriptor.colorAttachments[index]?.clearColor = MTLClearColorMake(Double(target.clear.x), Double(target.clear.y), Double(target.clear.z), Double(target.clear.w))
        }
        unsafe draw.depthTarget.map { target in
            attach(target, to: descriptor.depthAttachment)
            descriptor.depthAttachment.clearDepth = Double(target.clear.x)
        }
        return descriptor
    }
}

extension ResourceAccess { fileprivate init(_ stated: scheduling_access, stages: MTLStages) { self.init(reads: stated == .written ? [] : stages, writes: stated == .read ? [] : stages) } }

extension scheduling_draw {
    @unsafe fileprivate var depthTarget: scheduling_target? {
        let target: scheduling_target? = unsafe depth?.pointee
        return target?.resource == 0 ? nil : target
    }
}

extension MTLSize { fileprivate init(_ sides: (UInt32, UInt32, UInt32)) { self.init(width: Int(sides.0), height: Int(sides.1), depth: Int(sides.2)) } }

extension PipelineBlendMode {
    fileprivate init(_ stated: scheduling_blend) {
        self =
            switch stated {
            case .replaced: .disabled
            case .over: .premultipliedAlpha
            case .added: .additive
            case .multiplied: .multiplied
            }
    }
}

extension FunctionLinkage {
    fileprivate init(_ stated: scheduling_pass) {
        unsafe self.init(listed(stated.linked, stated.linked_count).map { name in unsafe String(cString: name) }, chain: stated.chain.map { chain in unsafe Chain(chain.pointee) })
    }
}

extension FunctionLinkage.Chain {
    fileprivate init(_ stated: scheduling_chain) {
        let steps = unsafe listed(stated.steps, stated.step_count).map { step in unsafe Step(String(cString: step.name), constants: constants(step.constants, step.constant_count)) }
        unsafe self.init(name: String(cString: stated.name), steps: steps, advance: stated.advance.map { name in unsafe String(cString: name) }, inputs: Int(stated.inputs))
    }
}
