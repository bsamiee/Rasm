@unsafe @preconcurrency internal import Metal
package import SchedulingLayout
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct PlanContent: Equatable, Sendable {
    struct Region: Equatable, Sendable {
        let origin: SIMD3<UInt32>
        let extent: SIMD3<UInt32>

        init(_ region: scheduling_region) {
            origin = SIMD3(region.origin.0, region.origin.1, region.origin.2)
            extent = SIMD3(region.extent.0, region.extent.1, region.extent.2)
        }

        var record: scheduling_region { scheduling_region(origin: (origin.x, origin.y, origin.z), extent: (extent.x, extent.y, extent.z)) }
    }

    let regions: [Region]
    let kind: scheduling_resource_kind
    let format: MTLPixelFormat
    let extent: SIMD3<Int>
    let levels: Int
    let bytes: Int

    var type: MTLTextureType {
        switch kind {
        case .volume: .type3D
        case .planes: .type2DArray
        case .plane, .buffer: .type2D
        }
    }

    func descriptor(_ usage: MTLTextureUsage, storage: MTLStorageMode = .private) throws(RenderingError) -> MTLTextureDescriptor {
        try RenderingError.require(format != .invalid, .pixelFormat(.invalid))
        let descriptor = MTLTextureDescriptor()
        (descriptor.pixelFormat, descriptor.usage, descriptor.storageMode) = (format, usage, storage)
        (descriptor.width, descriptor.height, descriptor.mipmapLevelCount) = (extent.x, extent.y, levels)
        (descriptor.textureType, descriptor.depth, descriptor.arrayLength) = (type, kind == .volume ? extent.z : 1, kind == .planes ? extent.z : 1)
        descriptor.placementSparsePageSize = regions.isEmpty ? descriptor.placementSparsePageSize : .size16
        return descriptor
    }

    func serves(_ stated: Self) -> Bool {
        kind == stated.kind && levels == stated.levels && bytes == stated.bytes && (stated.format == .invalid || format == stated.format) && (stated.extent == .zero || extent == stated.extent)
    }
}

@safe struct PlanResource {
    let source: scheduling_source
    let role: UInt32
    let pair: UInt32
    let identity: UInt64
    let content: PlanContent
    let isZeroed: Bool
    fileprivate let made: UnsafePointer<scheduling_plan>?

    fileprivate init(_ stated: scheduling_resource) {
        unsafe (source, role, pair, identity, isZeroed) = (stated.source, stated.role, stated.pair, stated.identity, stated.zeroed != 0)
        content = unsafe PlanContent(
            regions: listed(stated.regions, stated.region_count).map(PlanContent.Region.init), kind: stated.kind,
            format: MTLPixelFormat(rawValue: UInt(stated.format.rawValue)) ?? .invalid, extent: SIMD3(Int(stated.extent.0), Int(stated.extent.1), Int(stated.extent.2)),
            levels: max(Int(stated.levels), 1), bytes: Int(clamping: stated.bytes))
        unsafe made = stated.made
    }
}

private struct PlanTouch {
    let number: UInt32
    let access: ResourceAccess
    var isTarget = false

    var usage: MTLTextureUsage { isTarget ? .renderTarget : access.textureUsage }
}

private struct PlanUse {
    let groups: ClosedRange<Int>
    let usage: MTLTextureUsage
    let isWritten: Bool
    let needsContent: Bool

    var storage: MTLStorageMode { usage == .renderTarget && groups.count == 1 ? .memoryless : .private }
}

private struct PlanTouches {
    let bound: [PlanTouch]
    let targets: [scheduling_target]
    let hasDepth: Bool

    init(_ step: scheduling_pass) {
        let arguments = unsafe listed(step.arguments, step.argument_count).map { argument in unsafe PlanTouch(number: argument.resource, access: ResourceAccess(argument.access)) }
        let draw = unsafe step.draw?.pointee
        bound = unsafe (arguments + [PlanTouch(number: step.counted, access: .read(stages: .dispatch))]).filter { $0.number > 0 }
        targets = unsafe listed(draw?.targets, draw?.target_count ?? 0) + listed(draw?.depth, 1)
        hasDepth = unsafe draw?.depth != nil
    }

    var all: [PlanTouch] { bound + targets.map { target in PlanTouch(number: target.resource, access: ResourceAccess(target.access), isTarget: true) } }

    private var places: [SIMD3<UInt32>] { targets.map { target in SIMD3(target.resource, max(target.level, 1), max(target.plane, 1)) } }

    func joins(_ group: ArraySlice<Self>) -> Bool {
        let written = Set(group.flatMap(\.all).filter { !$0.access.writes.isEmpty }.map(\.number))
        let isContinued = !targets.isEmpty && places == group.first?.places && hasDepth == group.first?.hasDepth && targets.allSatisfy { $0.access != .written }
        return isContinued && written.union(targets.map(\.resource)).isDisjoint(with: bound.map(\.number))
    }
}

// --- [ASKING]

@safe struct PlanStorage: ~Copyable {
    private let bytes: UnsafeMutableRawBufferPointer

    init(count: Int = 1 << 15) { unsafe bytes = .allocate(byteCount: count, alignment: 16) }

    deinit { unsafe bytes.deallocate() }

    var resources: [PlanResource] { unsafe statedResources(of: bytes.load(as: scheduling_plan.self)) }

    borrowing func read<Value>(_ body: (scheduling_plan) throws(RenderingError) -> Value) throws(RenderingError) -> Value { try unsafe body(bytes.load(as: scheduling_plan.self)) }

    consuming func answered(
        _ request: scheduling_request, by ask: (UnsafePointer<scheduling_request>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>?) -> Int
    ) throws(RenderingError) -> Self {
        var refusal = unsafe scheduling_refusal()
        let room = unsafe bytes.count
        let needed = withUnsafePointer(to: request) { request in unsafe ask(request, bytes.baseAddress, room, &refusal) }
        switch needed {
        case 0: throw unsafe RenderingError(refusal)
        case ...room: return self
        default: return try unsafe Self(count: needed).answered(request, by: ask)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [PlanTouches] {
    fileprivate var groups: [Range<Int>] {
        indices.reduce(into: []) { groups, index in
            switch groups.last {
            case let group? where self[index].joins(self[group]): groups[groups.endIndex - 1] = group.lowerBound..<(index + 1)
            default: groups.append(index..<(index + 1))
            }
        }
    }

    fileprivate func uses(in groups: [Range<Int>]) -> [Int: PlanUse] {
        let touched = groups.enumerated().flatMap { number, steps in steps.flatMap { step in self[step].all.map { touch in (group: number, step: step, touch: touch) } } }
        return Dictionary(grouping: touched) { entry in Int(entry.touch.number) - 1 }.mapValues { entries in
            PlanUse(
                groups: entries[0].group...entries[entries.count - 1].group, usage: entries.reduce(into: []) { usage, entry in usage.formUnion(entry.touch.usage) },
                isWritten: entries.contains { !$0.touch.access.writes.isEmpty }, needsContent: entries.contains { $0.step == entries[0].step && !$0.touch.access.reads.isEmpty })
        }
    }
}

extension RenderingError {
    package init(_ refusal: scheduling_refusal) {
        let (limits, value, row) = unsafe (refusal.least...refusal.most, refusal.value, refusal.row)
        self =
            switch unsafe refusal.control.map({ unsafe String(cString: $0) }) {
            case let control?: .refused(Refusal(value, outside: limits, at: row == 0 ? control : "\(control)[\(row - 1)]", titled: control))
            case nil: .unavailable(.plan)
            }
    }
}

// --- [LOWERING]

extension PassGraph {
    @discardableResult public mutating func encode(_ plan: Pass.Plan) throws(RenderingError) -> Pass.Plan.Results {
        let (passes, results) = try slot.transients.passes(of: plan, changing: &plans, history: history)
        try encode(passes)
        return results
    }
}

extension Pass.Plan {
    public var reach: PictureWindows.Reach {
        get throws(RenderingError) {
            try unsafe asked(following: [:]).read { stated in
                let around = unsafe SIMD2(Int(stated.reach.0), Int(stated.reach.1))
                return PictureWindows.Reach(margin: around.min() == 0 ? nil : around &- 1, step: unsafe Int(stated.step))
            }
        }
    }
}

extension TransientPool {
    mutating func passes(of plan: Pass.Plan, changing changes: inout PlanChanges, history: FrameHistory) throws(RenderingError) -> (passes: [Pass], results: Pass.Plan.Results) {
        let pairs = changes.pairs(of: plan, in: history)
        let storage = try plan.asked(following: pairs)
        let (passes, resources, kept) = try unsafe storage.read { stated throws(RenderingError) in try unsafe lower(stated, of: plan, following: pairs, changing: &changes, history: history) }
        changes.keep(kept, on: plan.stream)
        return (passes, Pass.Plan.Results(resources: resources))
    }

    private mutating func lower(
        _ stated: scheduling_plan, of plan: Pass.Plan, filling filled: [UInt32: Pass.Plan.Resource] = [:], following pairs: [UInt32: Pass.Plan.Stream.Pair], changing changes: inout PlanChanges,
        history: FrameHistory
    ) throws(RenderingError) -> (passes: [Pass], resources: [UInt32: Pass.Plan.Resource], pairs: [UInt32: Pass.Plan.Stream.Pair]) {
        let (resources, steps) = unsafe (statedResources(of: stated), listed(stated.passes, stated.pass_count))
        let touches = unsafe steps.map { step in unsafe PlanTouches(step) }
        let groups = touches.groups
        let uses = touches.uses(in: groups)
        var kept = pairs
        var preparing: [Pass] = []
        var places = try resources.enumerated().map { index, resource throws(RenderingError) -> Pass.Plan.Resource? in
            switch (uses[index], resource.source) {
            case (nil, _): return nil
            case (_, .scratch): return resource.content.regions.isEmpty ? nil : try resource.content.made(on: device)
            case (_, .previous): return pairs[resource.pair]?.held?.resource
            case (_, .prepared):
                let (prepared, passes) = try prepare(resource, of: plan, changing: &changes, history: history)
                preparing += passes
                return prepared
            case (let use?, .next) where plan.stream != nil:
                let pair = kept[resource.pair] ?? Pass.Plan.Stream.Pair().standing(at: plan.step)
                let next = use.isWritten ? try pair.advanced(for: resource, on: device) : pair
                kept[resource.pair] = next
                return next.held?.resource
            case (let use?, .next), (let use?, .caller): return try bound(resource, as: use, of: plan, filling: filled)
            }
        }
        places.compactMap { $0?.texture }.forEach { texture in
            VolumePages.of(texture).map { pages in changes.mappings[ObjectIdentifier(texture)] = (texture, pages) }
        }
        let isLent = zip(resources, places).map { resource, place in place == nil && resource.source != .previous }
        let passes = try groups.enumerated().map { number, group throws(RenderingError) -> [Pass] in
            let entering = uses.filter { $1.groups.lowerBound == number }.sorted { left, right in left.key < right.key }
            _ = try entering.filter { index, _ in isLent[index] }.map { index, use throws(RenderingError) in places[index] = try lend(resources[index].content, use.usage, storage: use.storage) }
            let clears = entering.filter { index, _ in resources[index].isZeroed }.compactMap { index, _ in
                places[index]?.placement.map { placed in Pass.fill(placed.buffer, range: placed.offset..<(placed.offset + resources[index].content.bytes), value: 0) }
            }
            let isEnding = isLent.enumerated().map { index, isLent in isLent && uses[index]?.groups.upperBound == number }
            let pass = try unsafe pass(running: steps[group], in: places, isEnding: isEnding, of: plan)
            zip(places, isEnding).forEach { place, isEnding in (isEnding ? place?.allocation : nil).map { giveBack($0) } }
            return clears + [pass]
        }
        let settled = zip(resources, zip(places, isLent)).compactMap { resource, place -> (resource: PlanResource, place: Pass.Plan.Resource)? in
            place.1 ? nil : place.0.map { held in (resource, held) }
        }
        let supplied = Set(resources.filter { resource in resource.source == .caller }.map(\.role))
        let following = settled.filter { entry in entry.resource.source == .next }
        let copies = following.compactMap { next, place -> Pass? in
            supplied.contains(next.role) ? nil : plan.writing[next.role].flatMap { target in Pass.copy(from: place, to: target, bytes: next.content.bytes) }
        }
        let made = (settled.filter { entry in entry.resource.source == .caller } + following).map { resource, place -> (UInt32, Pass.Plan.Resource) in (resource.role, place) }
        return (preparing + passes.flatMap(\.self) + copies, Dictionary(made) { first, _ in first }, kept)
    }

    // --- [RESOURCES]

    private mutating func bound(_ resource: PlanResource, as use: PlanUse, of plan: Pass.Plan, filling filled: [UInt32: Pass.Plan.Resource]) throws(RenderingError) -> Pass.Plan.Resource? {
        let (written, read) = (filled[resource.role] ?? plan.writing[resource.role], filled[resource.role] ?? plan.reading[resource.role])
        let given =
            switch (use.needsContent && !resource.isZeroed, use.isWritten) {
            case (false, _): written
            case (true, true): written ?? read
            case (true, false): read ?? written
            }
        switch given {
        case .bytes(let bytes, let version, let accesses)?:
            try RenderingError.require(!use.isWritten && resource.content.kind == .buffer && bytes.count >= resource.content.bytes, .matchingExtent)
            return .buffer(try buffer(copying: bytes), version: version, accesses: accesses)
        case .expected?: throw .unmet(.requiredInput)
        case let given?:
            try RenderingError.require(resource.content.fits(given, isWritten: use.isWritten), .matchingExtent)
            return given
        case nil where resource.source == .next && !plan.making.contains(resource.role): return nil
        case nil:
            try RenderingError.require(use.isWritten, .requiredInput)
            return try resource.content.made(on: device)
        }
    }

    private mutating func prepare(_ resource: PlanResource, of plan: Pass.Plan, changing changes: inout PlanChanges, history: FrameHistory) throws(RenderingError) -> (Pass.Plan.Resource, [Pass]) {
        switch unsafe resource.made {
        case nil: throw .unmet(.requiredInput)
        case let making?:
            let read = unsafe statedResources(of: making.pointee).filter { $0.source == .caller && $0.role != resource.role }
            let versions = read.compactMap { input -> UInt64? in plan.reading[input.role]?.version }
            let key = versions.count == read.count ? PreparedResources.Key(identity: resource.identity, versions: versions) : nil
            switch key.flatMap({ key in changes.prepared[key] ?? history.prepared[key] }) {
            case let held?: return (held, [])
            case nil:
                let made =
                    switch key {
                    case nil: try lend(resource.content, .kept, storage: .private)
                    case _?: try resource.content.made(on: device)
                    }
                let passes = try unsafe lower(making.pointee, of: plan, filling: [resource.role: made], following: [:], changing: &changes, history: history).passes
                key.map { key in changes.prepared[key] = made }
                return (made, passes)
            }
        }
    }

    private mutating func lend(_ content: PlanContent, _ usage: MTLTextureUsage, storage: MTLStorageMode) throws(RenderingError) -> Pass.Plan.Resource {
        switch content.kind {
        case .buffer: return .buffer(try buffer(length: content.bytes, label: nil), accesses: [])
        case .plane, .planes, .volume: return .texture(try texture(content.descriptor(usage, storage: storage), label: nil))
        }
    }

    private mutating func texture(_ number: UInt32, level: UInt32, plane: UInt32, in places: [Pass.Plan.Resource?]) throws(RenderingError) -> (any MTLTexture)? {
        switch places.at(number)?.texture {
        case let whole? where level != 0 || plane != 0: return try view(of: whole, level: Int(level), plane: Int(plane))
        case let whole: return whole
        }
    }

    // --- [PASSES]

    private mutating func pass(running group: ArraySlice<scheduling_pass>, in places: [Pass.Plan.Resource?], isEnding: [Bool], of plan: Pass.Plan) throws(RenderingError) -> Pass {
        let step = unsafe group[group.startIndex]
        let function = unsafe String(cString: step.function)
        let weight = unsafe group.reduce(0.0) { total, step in unsafe total + (step.weight > 0 ? Double(step.weight) : 1) }
        switch unsafe step.draw {
        case let draw?:
            let commands = try unsafe group.map { step throws(RenderingError) in
                var command = try unsafe command(step, drawing: (step.draw ?? draw).pointee, in: places, of: plan)
                command.allowsSpareArguments = true
                return command
            }
            return Pass.render(descriptor: unsafe .drawing(draw.pointee, in: places, isEnding: isEnding), label: function, weight: weight) { commands }
        case nil:
            let origin = unsafe SIMD3(step.origin.0, step.origin.1, step.origin.2)
            let start: [Pass.Binding: Pass.Argument] = origin == .zero ? [:] : [.buffer(Int(shading_grid_origin_slot)): .value(origin)]
            let bindings = try unsafe arguments(of: step, at: .main, in: places, reaching: plan.reaching).merging(start) { _, start in start }
            var pass = try unsafe Pass(
                function, bindings: bindings, library: plan.library, constants: constants(step.constants, step.constant_count), linkage: FunctionLinkage(step),
                grid: Pass.Grid(step, in: places), cut: step.cut, weight: weight)
            pass.allowsSpareArguments = true
            return pass
        }
    }

    private mutating func command(_ step: scheduling_pass, drawing draw: scheduling_draw, in places: [Pass.Plan.Resource?], of plan: Pass.Plan) throws(RenderingError) -> Pass.RenderCommand {
        let compare = unsafe MTLCompareFunction(rawValue: UInt(draw.comparison.rawValue)) ?? .always
        let depth = unsafe listed(draw.depth, 1).first
        let state = RenderState(depthStencil: try depth.map { depth throws(RenderingError) in try device.depthStencilState(compare, writes: depth.access != .read) })
        let targets = unsafe listed(draw.targets, draw.target_count).map { target in RenderRequest.Attachment(blend: PipelineBlendMode(target.blend), writeMask: target.access == .read ? [] : .all) }
        let (geometry, object) = unsafe (String(cString: draw.vertex), draw.object.map { name in unsafe String(cString: name) })
        let inputs = try unsafe arguments(of: step, at: .vertex, in: places, reaching: plan.reaching)
        let outputs = try unsafe arguments(of: step, at: .main, in: places, reaching: plan.reaching)
        let (size, origin, threads, counted) = unsafe (MTLSize(step.grid), step.origin, groupSize(of: step), counts(of: step, in: places))
        func shader(_ stages: RenderRequest.Stages) -> Pass.RenderShader {
            unsafe .request(
                RenderRequest(stages, fragment: String(cString: step.function), attachments: targets, constants: constants(step.constants, step.constant_count), linkage: FunctionLinkage(step)),
                library: plan.library)
        }
        switch unsafe draw.primitive.type {
        case let primitive?:
            let shape =
                counted.map { buffer, offset in .indirect(primitive, arguments: buffer, offset: offset) }
                ?? Pass.Draw.primitives(primitive, vertexCount: size.width, vertexStart: Int(origin.0), instances: size.height, baseInstance: Int(origin.1))
            return .draw(shader(.vertex(geometry)), shape, vertexBindings: inputs, fragmentBindings: outputs, state: state)
        case nil:
            let shape = counted.map { buffer, offset in .indirect(arguments: buffer, offset: offset) } ?? Pass.MeshGrid.threadgroups(size)
            return .mesh(
                shader(.mesh(geometry, object: object)), shape, meshThreads: object == nil ? threads : nil, objectThreads: object == nil ? nil : threads,
                objectBindings: try unsafe arguments(of: step, at: .object, in: places, reaching: plan.reaching), meshBindings: inputs, fragmentBindings: outputs, state: state)
        }
    }

    private mutating func arguments(
        of step: scheduling_pass, at stage: scheduling_stage, in places: [Pass.Plan.Resource?], reaching: [any MTLResource]
    ) throws(RenderingError) -> [Pass.Binding: Pass.Argument] {
        let stated = unsafe listed(step.arguments, step.argument_count).filter { argument in unsafe argument.stage == stage }
        let handles = try unsafe stated.filter { argument in unsafe argument.kind == .handle }.map { handle throws(RenderingError) in
            let named = try unsafe texture(handle.resource, level: handle.level, plane: handle.plane, in: places)
            return unsafe (slot: Int(handle.slot), offset: Int(clamping: handle.offset), access: ResourceAccess(handle.access), texture: named)
        }
        let bindings = try unsafe stated.map { argument throws(RenderingError) -> (Pass.Binding, Pass.Argument)? in
            let (slot, offset, size) = unsafe (Int(argument.slot), Int(clamping: argument.offset), Int(clamping: argument.size))
            switch unsafe argument.kind {
            case .texture: return (.texture(slot), .texture(try unsafe texture(argument.resource, level: argument.level, plane: argument.plane, in: places)))
            case .buffer:
                let place = unsafe places.at(argument.resource)?.placement
                return place.map { place in (.buffer(slot), .buffer(place.buffer, offset: place.offset + offset, accesses: place.accesses)) }
            case .memory: return (.threadgroupMemory(slot), .threadgroupMemory(size))
            case .handle: return nil
            case .record:
                let bytes = unsafe Array(UnsafeRawBufferPointer(start: argument.bytes, count: argument.bytes == nil ? 0 : size))
                let named = handles.filter { $0.slot == slot }
                try RenderingError.require(named.allSatisfy { $0.offset <= bytes.count - MemoryLayout<MTLResourceID>.size }, .region)
                let record = named.reduce(into: bytes) { record, handle in
                    withUnsafeBytes(of: handle.texture?.gpuResourceID ?? MTLResourceID()) { id in unsafe record.replaceSubrange(handle.offset..<(handle.offset + id.count), with: id) }
                }
                let accesses = named.compactMap { handle in handle.texture.map { PassResourceUsage(resource: $0, access: handle.access) } }
                return (.buffer(slot), .bytes(record, accesses: accesses + reaching.map { resource in PassResourceUsage(resource: resource, access: .read(stages: .dispatch)) }))
            }
        }
        return Dictionary(bindings.compactMap(\.self)) { _, last in last }
    }
}

// --- [DECODING]

@unsafe private func listed<Item>(_ first: UnsafePointer<Item>?, _ count: Int) -> [Item] { unsafe Array(UnsafeBufferPointer(start: first, count: first == nil ? 0 : count)) }

@unsafe private func texts(_ first: UnsafePointer<UnsafePointer<CChar>>?, _ count: Int) -> [String] { unsafe listed(first, count).map { name in unsafe String(cString: name) } }

private func statedResources(of plan: scheduling_plan) -> [PlanResource] { unsafe listed(plan.resources, plan.resource_count).map { resource in unsafe PlanResource(resource) } }

@unsafe private func constants(_ first: UnsafePointer<scheduling_constant>?, _ count: Int) -> [Int: FunctionConstantValue] {
    let stated = unsafe listed(first, count)
    let entries = stated.map { constant in
        let type = MTLDataType(rawValue: UInt(constant.type.rawValue)) ?? MTLDataType.none
        return (Int(constant.index), type == .bool ? FunctionConstantValue.bool(constant.value != 0) : FunctionConstantValue(type: type, bits: constant.value))
    }
    return Dictionary(entries, uniquingKeysWith: { _, last in last })
}

private func groupSize(of step: scheduling_pass) -> MTLSize? { unsafe step.group.0 == 0 ? nil : MTLSize((step.group.0, max(step.group.1, 1), max(step.group.2, 1))) }

private func counts(of step: scheduling_pass, in places: [Pass.Plan.Resource?]) -> (buffer: any MTLBuffer, offset: Int)? {
    let (place, offset) = unsafe (places.at(step.counted)?.placement, Int(clamping: step.counted_offset))
    return place.map { place in (place.buffer, place.offset + offset) }
}

extension [Pass.Plan.Resource?] { fileprivate func at(_ number: UInt32) -> Pass.Plan.Resource? { indices.contains(Int(number) - 1) ? self[Int(number) - 1] : nil } }

extension Pass.Grid {
    fileprivate init(_ step: scheduling_pass, in places: [Pass.Plan.Resource?]) throws(RenderingError) {
        let (size, threads, unit, counted) = unsafe (MTLSize(step.grid), groupSize(of: step), step.unit, counts(of: step, in: places))
        self =
            switch (counted, unit) {
            case (nil, .threads): .threads(size, threadsPerThreadgroup: threads)
            case (nil, .groups): .threadgroups(size, threadsPerThreadgroup: threads)
            case (nil, .simdgroups): .cooperative(size, simdgroups: 1)
            case (let (buffer, offset)?, .threads): .indirect(arguments: buffer, offset: offset)
            case (let (buffer, offset)?, .groups): .indirectThreadgroups(arguments: buffer, offset: offset, threadsPerThreadgroup: threads)
            case (_?, .simdgroups): throw .unmet(.parameters)
            }
    }
}

extension MTL4RenderPassDescriptor {
    fileprivate static func drawing(_ draw: scheduling_draw, in places: [Pass.Plan.Resource?], isEnding: [Bool]) -> sending MTL4RenderPassDescriptor {
        func attach(_ target: scheduling_target, to attachment: MTLRenderPassAttachmentDescriptor?) {
            let place = Int(target.resource) - 1
            let texture = places.at(target.resource)?.texture
            let (level, plane, isVolume) = (max(Int(target.level), 1) - 1, max(Int(target.plane), 1) - 1, texture?.textureType == .type3D)
            attachment?.texture = texture
            attachment?.level = level
            attachment?.slice = isVolume ? 0 : plane
            attachment?.depthPlane = isVolume ? plane : 0
            attachment?.loadAction = target.access == .written ? .clear : .load
            attachment?.storeAction = isEnding.indices.contains(place) && isEnding[place] ? .dontCare : .store
        }
        let descriptor = MTL4RenderPassDescriptor()
        unsafe listed(draw.targets, draw.target_count).enumerated().forEach { index, target in
            attach(target, to: descriptor.colorAttachments[index])
            descriptor.colorAttachments[index]?.clearColor = MTLClearColorMake(Double(target.clear.x), Double(target.clear.y), Double(target.clear.z), Double(target.clear.w))
        }
        unsafe listed(draw.depth, 1).forEach { target in
            attach(target, to: descriptor.depthAttachment)
            descriptor.depthAttachment.clearDepth = Double(target.clear.x)
        }
        return descriptor
    }
}

extension ResourceAccess {
    fileprivate init(_ stated: scheduling_access) {
        self =
            switch stated {
            case .read: .read(stages: .dispatch)
            case .written: .write(stages: .dispatch)
            case .updated: .readWrite(stages: .dispatch)
            }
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

extension FunctionLinkage {
    fileprivate init(_ stated: scheduling_pass) { unsafe self.init(texts(stated.linked, stated.linked_count), chain: stated.chain.map { chain in unsafe Chain(chain.pointee) }) }
}

extension FunctionLinkage.Chain {
    fileprivate init(_ stated: scheduling_chain) {
        let steps = unsafe listed(stated.steps, stated.step_count).map { step in
            unsafe Step(String(cString: step.name), constants: constants(step.constants, step.constant_count))
        }
        unsafe self.init(name: String(cString: stated.name), steps: steps, advance: stated.advance.map { name in unsafe String(cString: name) }, inputs: Int(stated.inputs))
    }
}
