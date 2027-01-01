internal import Algorithms
internal import Containers
internal import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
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
    private let boxes: [Box]

    private struct Box: Hashable, Sendable {
        let origin: SIMD3<UInt32>
        let size: SIMD3<UInt32>

        var region: scheduling_region { scheduling_region(origin: (origin.x, origin.y, origin.z), extent: (size.x, size.y, size.z)) }
    }

    @unsafe init(_ stated: scheduling_resource, at index: Int, in storage: UnsafeRawBufferPointer) throws(RenderingError) {
        let kind = unsafe stated.kind
        self.kind = kind
        levels = unsafe max(Int(stated.levels), 1)
        bytes = try unsafe RenderingError.require(Int(exactly: stated.bytes), or: .refused(.init(.invalid, at: "resources[\(index)].bytes", stating: "The resource length exceeds the address space")))
        format = unsafe MTLPixelFormat(rawValue: UInt(stated.format.rawValue)) ?? .invalid
        let extent = unsafe SIMD3(stated.extent.0, stated.extent.1, stated.extent.2)
        self.extent = SIMD3(clamping: extent)
        let regions = try unsafe storage.list(stated.regions, stated.region_count, at: "resources[\(index)].regions")
        try RenderingError.require(regions.isEmpty || kind == .volume, .invalid, at: "resources[\(index)].regions", stating: "Sparse regions require a volume")
        boxes = try unsafe regions.enumerated().map { row, region throws(RenderingError) in
            let origin = SIMD3(region.origin.0, region.origin.1, region.origin.2)
            let size = SIMD3(region.extent.0, region.extent.1, region.extent.2)
            let fits = all(size .> SIMD3<UInt32>.zero) && all(origin .<= extent) && all(size .<= extent &- origin)
            try RenderingError.require(fits, .invalid, at: "resources[\(index)].regions[\(row)]", stating: "The region must be nonempty and contained in the volume")
            return Box(origin: origin, size: size)
        }
    }

    var isSparse: Bool { !boxes.isEmpty }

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
            return try .texture(isSparse ? VolumePages.back(texture, over: boxes.map(\.region), pageSize: descriptor.placementSparsePageSize) : texture)
        }
    }
}

@dynamicMemberLookup struct PlanResource: Sendable {
    struct State: Hashable, Sendable {
        let role: UInt32
        let identity: UInt64
        let content: PlanContent

        func serves(_ next: Self) -> Bool { role == next.role && identity == next.identity && content.serves(next.content) }
    }

    let source: scheduling_source
    let pair: UInt32
    let isZeroed: Bool
    let state: State

    subscript<Value>(dynamicMember path: KeyPath<State, Value>) -> Value { state[keyPath: path] }

    @unsafe static func resources(of plan: scheduling_plan, in storage: UnsafeRawBufferPointer, writing: [UInt32: Pass.Plan.Resource] = [:]) throws(RenderingError) -> [Self] {
        let resources = try unsafe storage.list(plan.resources, plan.resource_count, at: "resources")
        var written: UInt64 = 0
        return try unsafe resources.enumerated().map { index, stated throws(RenderingError) in
            let (source, role, pair) = unsafe (stated.source, stated.role, stated.pair)
            try RenderingError.require(source == .scratch || role < UInt64.bitWidth, .refused(.init(.invalid, at: "resources[\(index)].role", stating: "Role \(role) falls outside the role mask")))
            switch source {
            case .next, .previous:
                try RenderingError.require(pair < UInt64.bitWidth, .invalid, at: "resources[\(index)].pair", stating: "Pair \(pair) falls outside the stream mask")
                let bit = source == .next ? UInt64(1) << pair : 0
                try RenderingError.require(written & bit == 0, .repeated, at: "resources[\(index)].pair", stating: "Two resources write stream pair \(pair)")
                written |= bit
            case .prepared:
                let child = try unsafe RenderingError.require(stated.made, or: .refused(.init(.missing, at: "resources[\(index)].made", stating: "The prepared resource has no child plan")))
                try RenderingError.require(UInt(bitPattern: child) != UInt(bitPattern: storage.baseAddress), .circular, at: "resources[\(index)].made", stating: "A plan cannot prepare itself")
            case .caller, .scratch: break
            }
            var content = try unsafe PlanContent(stated, at: index, in: storage)
            content.format = source == .next && content.format == .invalid ? writing[role]?.format ?? .invalid : content.format
            let state = unsafe State(role: role, identity: stated.identity, content: content)
            return unsafe Self(source: source, pair: pair, isZeroed: source != .prepared && stated.zeroed != 0, state: state)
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

    static func back(_ texture: any MTLTexture, over regions: [scheduling_region], pageSize: MTLSparsePageSize) throws(RenderingError) -> any MTLTexture {
        let device = texture.device
        let tile = device.sparseTileSize(textureType: texture.textureType, pixelFormat: texture.pixelFormat, sampleCount: texture.sampleCount, sparsePageSize: pageSize)
        let bytes = device.sparseTileSizeInBytes(sparsePageSize: pageSize)
        try RenderingError.require(tile.nonempty != nil && bytes > 0, .pixelFormat(texture.pixelFormat))
        var rows: [MTL4UpdateSparseTextureMappingOperation] = []
        let count = regions.withUnsafeBufferPointer { boxes in
            withUnsafeMutablePointer(to: &rows) { rows in
                unsafe scheduling_tiles(
                    boxes.baseAddress, boxes.count, tile.width, tile.height, tile.depth,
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
        return texture
    }

    static func of(_ texture: any MTLTexture) -> VolumePages? { texture.isSparse == true && texture.textureType == .type3D ? volumes.withLock { volumes in volumes.object(forKey: texture) } : nil }

    func map(_ texture: any MTLTexture, on queue: any MTL4CommandQueue) {
        let rows = operations.withLock { rows in exchange(&rows, with: []) }
        (rows.isEmpty ? nil : queue)?.updateMappings(texture: texture, heap: heap, operations: rows)
    }
}

// --- [INTERVALS]

private struct PlanTouches {
    var arguments: [Int: scheduling_access]
    let targets: [scheduling_target]
    let hasDepth: Bool

    @unsafe init(_ step: scheduling_pass) {
        let draw = unsafe step.draw?.pointee
        let depth = unsafe draw?.depthTarget
        targets = unsafe Array(listed(draw?.targets, draw?.target_count ?? 0)) + [depth].compactMap(\.self)
        hasDepth = depth != nil
        let counted: [(Int, scheduling_access)] = unsafe step.counted == 0 ? [] : [(Int(step.counted) - 1, .read)]
        arguments = unsafe Dictionary(
            chain(
                listed(step.arguments, step.argument_count).lazy.compactMap { argument -> (Int, scheduling_access)? in
                    unsafe argument.resource == 0 ? nil : (Int(argument.resource) - 1, argument.access)
                }, counted)
        ) { first, second in first == second ? first : .updated }
    }

    func accepts(_ next: Self) -> Bool {
        func follows(_ target: scheduling_target, _ prior: scheduling_target) -> Bool {
            target.resource == prior.resource && (target.resource == 0 || target.access != .written && max(target.level, 1) == max(prior.level, 1) && max(target.plane, 1) == max(prior.plane, 1))
        }
        return !targets.isEmpty && hasDepth == next.hasDepth && next.targets.elementsEqual(targets, by: follows)
            && next.arguments.allSatisfy { index, access in arguments[index].map { previous in previous == .read && access == .read } ?? true }
            && targets.allSatisfy { target in
                let index = Int(target.resource) - 1
                return arguments[index] == nil && next.arguments[index] == nil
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
        var isWritten = false
        var usage: MTLTextureUsage = []
        var needsContent = false
        var readsGiven = false

        var storage: MTLStorageMode { usage == .renderTarget && !needsContent && first == last ? .memoryless : .private }

        func usage(of format: MTLPixelFormat) -> MTLTextureUsage { usage.isSuperset(of: [.shaderRead, .shaderWrite]) && format.layout.supports_atomics ? usage.union(.shaderAtomic) : usage }
    }

    fileprivate private(set) var groups: [Group] = []
    fileprivate private(set) var uses: [Use?]
    fileprivate var active: [(index: Int, use: Use)] { uses.enumerated().compactMap { index, use in use.map { (index, $0) } } }

    @unsafe fileprivate init(_ passes: UnsafeBufferPointer<scheduling_pass>, resources: [PlanResource]) {
        uses = Array(repeating: nil, count: resources.count)
        var active: PlanTouches?
        var writes: [UInt32: Int] = [:]
        unsafe passes.enumerated().forEach { step, pass in
            let next = unsafe PlanTouches(pass)
            switch groups.indices.last {
            case let index? where active?.accepts(next) == true:
                groups[index].steps = groups[index].steps.lowerBound..<(step + 1)
                active?.arguments.merge(next.arguments) { prior, _ in prior }
            default:
                groups.append(Group(steps: step..<(step + 1)))
                active = next
            }
            let group = groups.count - 1
            func touch(_ index: Int, _ access: scheduling_access, target: Bool) {
                let (resource, reading, writing) = (resources[index], access != .written, access != .read)
                var use = uses[index] ?? Use(first: group, last: group, firstStep: step)
                use.last = group
                use.isWritten = use.isWritten || writing
                use.usage.formUnion(target ? .renderTarget : (reading ? MTLTextureUsage.shaderRead : []).union(writing ? .shaderWrite : []))
                use.needsContent = use.needsContent || (reading && use.firstStep == step && !resource.isZeroed)
                uses[index] = use
                writes[resource.role] = writes[resource.role] ?? (resource.source == .caller && writing ? step : nil)
            }
            next.arguments.forEach { index, access in touch(index, access, target: false) }
            next.targets.lazy.filter { target in target.resource > 0 }.forEach { target in touch(Int(target.resource) - 1, target.access, target: true) }
        }
        self.active.forEach { index, use in
            groups[use.first].entering.append(index)
            groups[use.last].leaving.append(index)
            uses[index]?.readsGiven = use.needsContent && use.firstStep <= (writes[resources[index].role] ?? .max)
        }
    }
}

// --- [LOWERING]

@safe private struct DecodedPlan {
    @unsafe let passes: UnsafeBufferPointer<scheduling_pass>
    let shape: UInt64
    let resources: [PlanResource]
    let intervals: PlanIntervals
    let preparations: [(places: [Int], child: DecodedPlan)]

    @unsafe init(_ stated: scheduling_plan, _ resources: [PlanResource], in bytes: UnsafeRawBufferPointer, ancestors: Set<UInt>, pool: inout TransientPool) throws(RenderingError) {
        let steps = try unsafe bytes.passes(of: stated, resources: resources)
        let shape = unsafe stated.shape
        let intervals = unsafe pool.intervals(of: steps, resources: resources, shape: shape)
        unsafe passes = steps
        (self.shape, self.resources, self.intervals) = (shape, resources, intervals)
        let native = unsafe listed(stated.resources, stated.resource_count)
        let outputs = resources.indices.lazy.filter { index in resources[index].source == .prepared }
        let siblings = OrderedDictionary(grouping: outputs) { index in unsafe UInt(bitPattern: native[index].made) }
        preparations = try siblings.map { address, places throws(RenderingError) in
            let first = places[0]
            try RenderingError.require(!ancestors.contains(address), .circular, at: "resources[\(first)].made", stating: "A preparation refers to an enclosing plan")
            let child = try unsafe bytes.list(native[first].made, 1, at: "resources[\(first)].made")[0]
            let outputs = try unsafe PlanResource.resources(of: child, in: bytes)
            return try unsafe (places, DecodedPlan(child, outputs, in: bytes, ancestors: ancestors.union([address]), pool: &pool))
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

    var pairs: [UInt32: Pass.Plan.Stream.Pair] { stream?.standing(at: plan.step) ?? [:] }

    mutating func lower(
        _ decoded: DecodedPlan, filling filled: [UInt32: Pass.Plan.Resource] = [:], in pool: inout TransientPool
    ) throws(RenderingError) -> (passes: [Pass], results: [UInt32: Pass.Plan.Resource]) {
        let (resources, intervals, earlier) = (decoded.resources, decoded.intervals, pairs)
        let steps = unsafe decoded.passes
        var borrowed: [any MTLResource] = []
        defer { borrowed.forEach { resource in pool.giveBack(resource) } }
        let (preparing, prepared) = try prepare(decoded, borrowing: &borrowed, in: &pool)
        var places = [Pass.Plan.Resource?](repeating: nil, count: resources.count)
        var results: [UInt32: Pass.Plan.Resource] = [:]
        var targets = filled
        var outputs: [UInt32: Int] = [:]
        let ordered = intervals.active.sorted { earlier, later in earlier.use.firstStep < later.use.firstStep }
        let copies = try ordered.map { index, use throws(RenderingError) -> Pass? in
            let resource = resources[index]
            let role = resource.role
            let binding: (place: Pass.Plan.Resource?, copy: Pass?)
            switch resource.source {
            case .prepared: binding = (prepared[index], nil)
            case .previous:
                let previous = earlier[resource.pair]?.content(serving: resource, on: pool.device)
                binding = (try RenderingError.require(previous, or: .unmet(.requiredInput)), nil)
            case .next where stream != nil:
                binding = try advanced(resource, as: use, from: earlier[resource.pair], on: pool.device)
                outputs[role] = outputs[role].flatMap { prior in resources[prior].pair < resource.pair ? prior : nil } ?? index
            case .next where !plan.making.contains(role) && plan.writing[role] == nil, .scratch: binding = (try scratch(resource, as: use, on: pool.device), nil)
            case .caller, .next:
                binding = try bound(resource, as: use, filling: targets[role], in: &pool)
                targets[role] = use.isWritten || resource.isZeroed ? binding.place : targets[role]
                results[role] = targets[role] ?? binding.place
            }
            switch binding.place {
            case let place?:
                try resource.content.require(place, on: pool.device, usage: use.usage(of: resource.content.format))
                switch place {
                case .buffer(let buffer, let offset, _, let version, let accesses):
                    places[index] = .buffer(buffer, offset: offset, length: resource.content.bytes, version: version, accesses: accesses)
                default: places[index] = place
                }
            case nil: try RenderingError.require(resource.source != .prepared, .requiredInput)
            }
            return binding.copy
        }
        var lent: [Int: any MTLResource] = [:]
        defer { lent.values.forEach { resource in pool.giveBack(resource) } }
        let passes = try intervals.groups.map { group throws(RenderingError) -> [Pass] in
            let entering = group.entering.filter { index in places[index] == nil }
            try entering.forEach { index throws(RenderingError) in
                let usage = decoded.usage(of: index) ?? []
                let storage = intervals.uses[index]?.storage ?? .private
                let made = try pool.lend(resources[index].content, usage: usage, storage: storage)
                places[index] = made
                lent[index] = made.allocation
            }
            let empty = group.entering.filter { index in resources[index].isZeroed }
            let clears = try empty.map { index throws(RenderingError) -> Pass? in
                let placement = try places[index]?.placement
                return placement.map { place in Pass.fill(place.buffer, range: place.bytes.prefix(resources[index].content.bytes), value: 0) }
            }
            let ending = group.leaving.filter { index in lent[index] != nil }
            let command = try unsafe pass(running: steps[group.steps], in: places, ending: ending, from: &pool)
            ending.compactMap { index in lent.removeValue(forKey: index) }.forEach { resource in pool.giveBack(resource) }
            return clears.compactMap(\.self) + [command]
        }
        let kept = try outputs.values.sorted().filter { index in results[resources[index].role] == nil }.map { index throws(RenderingError) -> Pass? in
            let resource = resources[index]
            let place = try RenderingError.require(places[index], or: .unmet(.requiredInput))
            let target = try plan.writing[resource.role].map { given throws(RenderingError) in try destination(given, for: resource, usage: .shaderWrite, on: pool.device) } ?? place
            try resource.content.require(target, on: pool.device, usage: [])
            results[resource.role] = target
            return try place.copy(to: target, bytes: resource.content.bytes)
        }
        let before = preparing + copies.compactMap(\.self)
        let after = kept.compactMap(\.self)
        return (before + Array(passes.joined()) + after, results)
    }

    private func scratch(_ resource: PlanResource, as use: PlanIntervals.Use, on device: any MTLDevice) throws(RenderingError) -> Pass.Plan.Resource? {
        try RenderingError.require(!use.needsContent, .requiredInput)
        return try resource.content.isSparse ? resource.content.made(on: device, usage: use.usage(of: resource.content.format)) : nil
    }

    private mutating func advanced(
        _ resource: PlanResource, as use: PlanIntervals.Use, from pair: Pass.Plan.Stream.Pair?, on device: any MTLDevice
    ) throws(RenderingError) -> (place: Pass.Plan.Resource?, copy: Pass?) {
        let previous = try !use.isWritten || use.needsContent ? RenderingError.require(pair?.content(serving: resource, on: device), or: .unmet(.requiredInput)) : nil
        let step = plan.step
        let next = try use.isWritten ? stream?.advance(resource, from: pair, at: step, on: device) : nil
        let copy = try next.flatMap { next throws(RenderingError) in try previous?.copy(to: next, bytes: resource.content.bytes) }
        return (next ?? previous, copy)
    }

    private mutating func bound(
        _ resource: PlanResource, as use: PlanIntervals.Use, filling filled: Pass.Plan.Resource?, in pool: inout TransientPool
    ) throws(RenderingError) -> (place: Pass.Plan.Resource?, copy: Pass?) {
        let (role, usage) = (resource.role, use.usage(of: resource.content.format))
        let written = filled ?? plan.writing[role]
        let read = use.readsGiven ? plan.reading[role] ?? plan.writing[role] : written
        switch (use.needsContent, use.isWritten, written) {
        case (false, false, _) where !resource.isZeroed: throw .unmet(.requiredInput)
        case (false, _, _): return (try destination(written, for: resource, usage: usage, on: pool.device), nil)
        case (true, _, .destination?): throw .unmet(.requiredInput)
        case (true, false, _): return (try input(read, for: role, in: &pool), nil)
        case (true, true, _):
            let before = try input(read, for: role, in: &pool)
            let target = try written == nil && uploads[role] == nil ? before : destination(written, for: resource, usage: usage, on: pool.device)
            return (target, try before.copy(to: target, bytes: resource.content.bytes))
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
        let needed = decoded.preparations.filter { group in group.places.contains { index in decoded.intervals.uses[index] != nil } }
        let prepared = try needed.map { places, child throws(RenderingError) -> (passes: [Pass], places: [(Int, Pass.Plan.Resource)]) in
            let callers = Dictionary(grouping: child.resources.indices.filter { index in child.resources[index].source == .caller }) { index in child.resources[index].role }
            let byRole = Dictionary(grouping: places) { index in resources[index].role }
            let outputs = try places.uniqued { index in resources[index].role }.map { index throws(RenderingError) -> PreparedResources.Key.Output in
                let state = resources[index].state
                let shared = byRole[state.role, default: []]
                let supplied = callers[state.role, default: []]
                try RenderingError.require(
                    shared.allSatisfy { place in resources[place].state == state }, .repeated, at: "resources[\(index)].role", stating: "One prepared role describes different outputs")
                try RenderingError.require(
                    supplied.contains { place in child.intervals.uses[place]?.isWritten == true || child.resources[place].isZeroed && child.intervals.uses[place] != nil }, .missing,
                    at: "resources[\(index)].made", stating: "The child plan does not produce role \(state.role)")
                let parent = shared.reduce(MTLTextureUsage.shaderRead) { usage, place in usage.union(decoded.usage(of: place) ?? []) }
                let usage = supplied.reduce(parent) { usage, place in usage.union(child.intervals.uses[place]?.usage(of: state.content.format) ?? []) }
                return PreparedResources.Key.Output(state: state, usage: usage.rawValue)
            }
            let reusable = child.shape != 0 && plan.reaching.isEmpty && places.allSatisfy { place in decoded.intervals.uses[place]?.isWritten != true }
            let inputs = try reusable ? inputs(of: child, producing: places.map { resources[$0].role }) : []
            let known = inputs.compactMap(\.self)
            let key =
                reusable && known.count == inputs.count
                ? PreparedResources.Key(bundles: library.bundles, pipelines: library.injected.map(ObjectIdentifier.init), shape: child.shape, outputs: outputs, inputs: known) : nil
            let ready = key.flatMap { key in changes.prepared[key]?.current(for: key) ?? history.prepared.value(for: key) }
            let (passes, filled) = try ready.map { cached in ([Pass](), cached.resources) }.value { () throws(RenderingError) in
                let made = try outputs.map { output throws(RenderingError) -> (UInt32, Pass.Plan.Resource) in
                    let (content, usage) = (output.state.content, MTLTextureUsage(rawValue: output.usage))
                    switch key {
                    case nil where !content.isSparse:
                        let place = try pool.lend(content, usage: usage, storage: .private)
                        borrowed.append(try RenderingError.require(place.allocation, or: .unmet(.requiredInput)))
                        return (output.state.role, place)
                    default: return (output.state.role, try content.made(on: pool.device, usage: usage, options: .storageModePrivate))
                    }
                }
                let filled = Dictionary(uniqueKeysWithValues: made)
                let passes = try lower(child, filling: filled, in: &pool).passes
                switch key {
                case let key?: changes.prepared[key] = PreparedResources.Outputs(filled, for: key, in: plan, library: library)
                case nil: break
                }
                return (passes, filled)
            }
            return (passes, places.compactMap { index in filled[resources[index].role].map { place in (index, place) } })
        }
        return (prepared.flatMap(\.passes), Dictionary(uniqueKeysWithValues: prepared.flatMap(\.places)))
    }

    private func inputs(of decoded: DecodedPlan, producing roles: [UInt32]) throws(RenderingError) -> [PreparedResources.Key.Input?] {
        let external = zip(decoded.resources, decoded.intervals.uses).contains { resource, use in
            resource.source == .caller && use != nil && (resource.isZeroed || use?.isWritten == true) && !roles.contains(resource.role)
        }
        let sources = zip(decoded.resources, decoded.intervals.uses).filter { resource, use in
            switch resource.source {
            case .next, .previous: use != nil
            case .caller: use?.readsGiven == true
            case .scratch, .prepared: false
            }
        }
        let own = try sources.map { resource, _ throws(RenderingError) in
            try resource.source == .caller ? PreparedResources.Key.Input(resource, reading: plan.reading[resource.role] ?? plan.writing[resource.role]) : nil
        }
        let nested = try decoded.preparations.map { group throws(RenderingError) -> [PreparedResources.Key.Input?] in
            try group.child.shape == 0 ? [nil] : inputs(of: group.child, producing: group.places.map { decoded.resources[$0].role })
        }
        return external ? [nil] : own + nested.joined()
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
        let named = unsafe stated.filter { argument in unsafe argument.kind == .handle }
        let handles = try unsafe named.map { handle throws(RenderingError) -> (slot: UInt32, offset: Int, access: ResourceAccess, texture: (any MTLTexture)?) in
            unsafe (handle.slot, Int(handle.offset), ResourceAccess(handle.access, stages: stages), try texture(handle))
        }
        var references = Dictionary(grouping: handles, by: \.slot)
        let bindings = try unsafe stated.map { argument throws(RenderingError) -> (Pass.Binding, Pass.Argument)? in
            let (slot, size) = unsafe (Int(argument.slot), Int(argument.size))
            switch unsafe argument.kind {
            case .texture: return (.texture(slot), .texture(try unsafe texture(argument)))
            case .buffer where unsafe argument.resource == 0: return nil
            case .buffer:
                let (buffer, bytes, accesses) = try unsafe places.buffer(at: argument.resource, offset: argument.offset, size: size)
                return (.buffer(slot), .buffer(buffer, offset: bytes.lowerBound, length: bytes.count, accesses: accesses))
            case .memory: return (.threadgroupMemory(slot), .threadgroupMemory(size))
            case .handle: return nil
            case .record:
                var record = unsafe Array(UnsafeRawBufferPointer(start: argument.bytes, count: size))
                let named = unsafe references.removeValue(forKey: argument.slot) ?? []
                try named.forEach { handle throws(RenderingError) in
                    let id = handle.texture?.gpuResourceID ?? MTLResourceID()
                    let length = MemoryLayout<MTLResourceID>.size
                    try RenderingError.require(
                        handle.offset <= record.count - length, .invalid, at: "record[\(slot)].offset", stating: "A texture identifier at byte \(handle.offset) exceeds the \(record.count)-byte record"
                    )
                    withUnsafeBytes(of: id) { bytes in unsafe record.replaceSubrange(handle.offset..<(handle.offset + length), with: bytes) }
                }
                return (.buffer(slot), .bytes(record, accesses: named.compactMap { handle in handle.texture.map { texture in PassResourceUsage(resource: texture, access: handle.access) } }))
            }
        }
        switch references.keys.min() {
        case let slot?: throw .refused(.init(.missing, at: "record[\(slot)]", stating: "A texture handle has no record at its slot"))
        case nil:
            let entries = bindings.compactMap(\.self)
            let bound = Dictionary(entries) { first, _ in first }
            try RenderingError.require(bound.count == entries.count, .repeated, at: "arguments", stating: "Two arguments occupy one binding in the same stage")
            return bound
        }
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
        let (passes, results) = try unsafe plan.asked(using: &storage, following: lowering.pairs, on: device) { stated, resources, bytes throws(RenderingError) in
            let root = UInt(bitPattern: bytes.baseAddress)
            let decoded = try unsafe DecodedPlan(stated, resources, in: bytes, ancestors: [root], pool: &self)
            return try lowering.lower(decoded, in: &self)
        }
        let unwritten = plan.writing.first { role, resource in
            switch (resource, results[role]) {
            case (.expected, _), (.bytes, _), (.destination, nil): true
            case (.destination, .some), (.texture, _), (.buffer, _): false
            }
        }
        try RenderingError.require(unwritten == nil, .requiredInput)
        switch lowering.stream {
        case let stream?: lowering.changes.keep(stream)
        case nil: break
        }
        changes = lowering.changes
        return (passes, Pass.Plan.Results(resources: results))
    }

    @unsafe fileprivate mutating func intervals(of steps: UnsafeBufferPointer<scheduling_pass>, resources: [PlanResource], shape: UInt64) -> PlanIntervals {
        switch shape {
        case 0: return unsafe PlanIntervals(steps, resources: resources)
        case let shape:
            switch planIntervals[shape] {
            case let known? where known.uses.count == resources.count && (known.groups.last?.steps.upperBound ?? 0) == steps.count: return known
            default:
                let intervals = unsafe PlanIntervals(steps, resources: resources)
                planIntervals[shape] = intervals
                return intervals
            }
        }
    }

    fileprivate mutating func lend(_ content: PlanContent, usage: MTLTextureUsage, storage: MTLStorageMode) throws(RenderingError) -> Pass.Plan.Resource {
        switch content.kind {
        case .buffer: .buffer(try buffer(length: max(content.bytes, 1), label: nil), length: content.bytes, accesses: [])
        case .plane, .planes, .volume: .texture(try texture(content.descriptor(usage, storage: storage), label: nil))
        }
    }
}

extension Pass.Plan.Resource {
    fileprivate func copy(to target: Self, bytes: Int) throws(RenderingError) -> Pass? {
        switch try (placement, target.placement) {
        case (let source?, let target?):
            try RenderingError.require(bytes <= source.bytes.count && bytes <= target.bytes.count, .matchingExtent)
            let (start, offset) = (source.bytes.lowerBound, target.bytes.lowerBound)
            return source.buffer === target.buffer && start == offset || bytes == 0 ? nil : .copy(from: source.buffer, to: target.buffer, size: bytes, sourceOffset: start, targetOffset: offset)
        case (nil, nil):
            let source = try RenderingError.require(texture, or: .unmet(.matchingExtent))
            let target = try RenderingError.require(target.texture, or: .unmet(.matchingExtent))
            return source === target ? nil : .copy(from: source, to: target)
        default: throw .unmet(.matchingExtent)
        }
    }
}

// --- [DECODING]

extension UnsafeRawBufferPointer {
    @unsafe fileprivate func passes(of plan: scheduling_plan, resources: [PlanResource]) throws(RenderingError) -> UnsafeBufferPointer<scheduling_pass> {
        let passes = try unsafe list(plan.passes, plan.pass_count, at: "passes")
        try unsafe passes.enumerated().forEach { index, step throws(RenderingError) in
            try unsafe name(step.function)
            let arguments = try unsafe list(step.arguments, step.argument_count, at: "passes[\(index)].arguments")
            let (counted, start) = unsafe (Int(step.counted) - 1, step.counted_offset)
            try RenderingError.require(
                counted < 0 || resources.indices.contains(counted) && resources[counted].content.kind == .buffer,
                .refused(.init(.invalid, at: "passes[\(index)].counted", stating: "The indirect buffer is absent from the plan")))
            try RenderingError.require(
                counted < 0 || start <= resources[counted].content.bytes,
                .refused(.init(.invalid, at: "passes[\(index)].counted_offset", stating: "The indirect offset lies outside the declared buffer")))
            try unsafe arguments.enumerated().forEach { slot, argument throws(RenderingError) in
                let (number, kind, size, offset) = unsafe (argument.resource, argument.kind, argument.size, argument.offset)
                let place = Int(number) - 1
                try RenderingError.require(
                    place < 0 || resources.indices.contains(place) && (resources[place].content.kind == .buffer) == (kind == .buffer),
                    .refused(.init(.invalid, at: "passes[\(index)].arguments[\(slot)].resource", stating: "Resource \(number) cannot supply this argument")))
                try RenderingError.require(
                    size <= Int.max && offset <= Int.max - Int(size), .refused(.init(.invalid, at: "passes[\(index)].arguments[\(slot)]", stating: "The argument byte range is too large")))
                switch kind {
                case .record: _ = try unsafe list(argument.bytes?.assumingMemoryBound(to: UInt8.self), Int(size), at: "passes[\(index)].arguments[\(slot)].bytes")
                case .buffer where place >= 0:
                    let length = resources[place].content.bytes
                    let start = Int(offset)
                    try RenderingError.require(
                        (start == 0 || start < length) && Int(size) <= length - start,
                        .refused(.init(.invalid, at: "passes[\(index)].arguments[\(slot)].offset", stating: "The argument lies outside its \(length)-byte buffer")))
                case .handle, .memory, .texture, .buffer: break
                }
            }
            let draws = try unsafe list(step.draw, step.draw == nil ? 0 : 1, at: "passes[\(index)].draw")
            try unsafe draws.forEach { draw throws(RenderingError) in
                try unsafe name(draw.vertex)
                try unsafe name(draw.object)
                try RenderingError.require(unsafe draw.target_count <= scheduling_color_limit, .invalid, at: "passes[\(index)].draw.targets", stating: "The draw has too many color attachments")
                let colors = try unsafe list(draw.targets, draw.target_count, at: "passes[\(index)].draw.targets")
                let depth = try unsafe list(draw.depth, draw.depth == nil ? 0 : 1, at: "passes[\(index)].draw.depth")
                let fits = unsafe chain(colors, depth).allSatisfy { target in
                    let place = Int(target.resource) - 1
                    return place < 0 || resources.indices.contains(place) && resources[place].content.kind != .buffer
                }
                try RenderingError.require(fits, .refused(.init(.invalid, at: "passes[\(index)].draw", stating: "A draw target has no texture in the plan")))
            }
            _ = try unsafe list(step.constants, step.constant_count, at: "passes[\(index)].constants")
            let linked = try unsafe list(step.linked, step.linked_count, at: "passes[\(index)].linked")
            try unsafe linked.forEach { function throws(RenderingError) in try unsafe name(function) }
            let chains = try unsafe list(step.chain, step.chain == nil ? 0 : 1, at: "passes[\(index)].chain")
            try unsafe chains.forEach { chain throws(RenderingError) in
                try unsafe name(chain.name)
                try unsafe name(chain.advance)
                let functions = try unsafe list(chain.steps, chain.step_count, at: "passes[\(index)].chain.steps")
                try unsafe functions.enumerated().forEach { row, function throws(RenderingError) in
                    try unsafe name(function.name)
                    _ = try unsafe list(function.constants, function.constant_count, at: "passes[\(index)].chain.steps[\(row)].constants")
                }
            }
        }
        return unsafe passes
    }

    @unsafe private func name(_ pointer: UnsafePointer<CChar>?) throws(RenderingError) {
        let start = Int(clamping: UInt(bitPattern: pointer) &- UInt(bitPattern: baseAddress))
        switch start {
        case ...count:
            let terminated = unsafe self[start...].contains(0)
            try RenderingError.require(start >= PlanStorage.headerSize && terminated, .malformed, at: "function", stating: "The function name exceeds the plan")
        default: return
        }
    }

    @unsafe fileprivate func list<Item>(_ first: UnsafePointer<Item>?, _ count: Int, at place: @autoclosure () -> String) throws(RenderingError) -> UnsafeBufferPointer<Item> {
        let address = UInt(bitPattern: first)
        let start = Int(clamping: address &- UInt(bitPattern: baseAddress))
        let end = self.count
        let fits = count > 0 && start >= PlanStorage.headerSize && start <= end && count <= (end - start) / MemoryLayout<Item>.stride
        try RenderingError.require(
            count == 0 || fits && address.isMultiple(of: UInt(MemoryLayout<Item>.alignment)), .refused(.init(.malformed, at: place(), stating: "The list lies outside the plan or is misaligned")))
        return unsafe UnsafeBufferPointer(start: count == 0 ? nil : first, count: count)
    }
}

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
        try RenderingError.require(
            offset <= Int.max - size && offset < UInt64(whole.count),
            .refused(.init(.invalid, at: "resources[\(Int(number) - 1)].offset", stating: "Byte \(offset) cannot address this \(whole.count)-byte binding")))
        let start = whole.lowerBound + Int(offset)
        try RenderingError.require(size <= whole.upperBound - start, .region)
        return (buffer, start..<(size == 0 ? whole.upperBound : start + size), resource?.accesses)
    }

    @unsafe fileprivate func counts(of step: scheduling_pass) throws(RenderingError) -> (buffer: any MTLBuffer, offset: Int)? {
        switch unsafe step.counted {
        case 0: return nil
        case let number:
            let size: Int =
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
        switch unsafe draw.depthTarget {
        case nil: return descriptor
        case let target?:
            attach(target, to: descriptor.depthAttachment)
            descriptor.depthAttachment.clearDepth = Double(target.clear.x)
            return descriptor
        }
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
