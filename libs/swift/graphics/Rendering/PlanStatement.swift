@unsafe @preconcurrency internal import Metal
package import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct PlanContent: Equatable, Sendable {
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

    func descriptor(_ usage: MTLTextureUsage, storage: MTLStorageMode = .private) -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor()
        (descriptor.pixelFormat, descriptor.usage, descriptor.storageMode) = (format, usage, storage)
        (descriptor.width, descriptor.height, descriptor.mipmapLevelCount) = (extent.x, extent.y, levels)
        (descriptor.textureType, descriptor.depth, descriptor.arrayLength) = (type, kind == .volume ? extent.z : 1, kind == .planes ? extent.z : 1)
        return descriptor
    }

    func serves(_ stated: Self) -> Bool {
        kind == stated.kind && levels == stated.levels && bytes == stated.bytes && (stated.format == .invalid || format == stated.format) && (stated.extent == .zero || extent == stated.extent)
    }
}

struct PlanStatement: Sendable {
    struct Resource: Sendable {
        let source: scheduling_source
        let role: UInt32
        let pair: UInt32
        let identity: UInt64
        let content: PlanContent
        let isZeroed: Bool
        let made: PlanStatement?
    }

    struct Part: Equatable, Sendable {
        let place: Int
        let level: Int
        let plane: Int
    }

    struct Argument: Sendable {
        enum Value: Sendable {
            case texture(Part?)
            case buffer(place: Int?, offset: Int)
            case record([UInt8])
            case handle(Part?, offset: Int)
            case memory(Int)
        }

        let slot: Int
        let stage: scheduling_stage
        let access: scheduling_access
        let value: Value

        var place: Int? {
            switch value {
            case .texture(let part), .handle(let part, _): part?.place
            case .buffer(let place, _): place
            case .record, .memory: nil
            }
        }
    }

    struct Target: Sendable {
        let part: Part
        let access: scheduling_access
        let blend: PipelineBlendMode
        let clear: MTLClearColor
    }

    struct Draw: Sendable {
        let vertex: String
        let object: String?
        let colors: [Target]
        let depth: Target?
        let primitive: scheduling_primitive
        let compare: MTLCompareFunction

        var targets: [Target] { colors + [depth].compactMap(\.self) }
    }

    struct Step: Sendable {
        let function: String
        let linkage: FunctionLinkage
        let constants: FunctionConstants
        let arguments: [Argument]
        let draw: Draw?
        let grid: MTLSize
        let origin: SIMD3<UInt32>
        let unit: scheduling_unit
        let group: MTLSize?
        let counted: (place: Int, offset: Int)?
        let weight: Double
        let cut: scheduling_axis_flags

        fileprivate var touches: [(place: Int, access: scheduling_access, usage: MTLTextureUsage)] {
            let bound = arguments.compactMap { argument in argument.place.map { ($0, argument.access, argument.access.usage) } }
            return bound + (draw?.targets ?? []).map { ($0.part.place, $0.access, .renderTarget) } + [counted].compactMap { $0.map { ($0.place, .read, []) } }
        }

        fileprivate func joins(_ group: [Self]) -> Bool {
            switch (group.first?.draw, draw) {
            case (let first?, let next?):
                let written = Set(group.flatMap(\.touches).filter { $0.access != .read }.map(\.place))
                let bound = arguments.compactMap(\.place) + [counted].compactMap { $0?.place }
                let isContinued = first.targets.map(\.part) == next.targets.map(\.part) && (first.depth == nil) == (next.depth == nil) && next.targets.allSatisfy { $0.access != .written }
                return isContinued && written.union(next.targets.map(\.part.place)).isDisjoint(with: bound)
            default: return false
            }
        }
    }

    struct Use: Sendable {
        var first: (group: Int, step: Int)?
        var last = 0
        var usage: MTLTextureUsage = []
        var isWritten = false
        var needsContent = false

        var staysInTile: Bool { usage == .renderTarget && first?.group == last }
    }

    let resources: [Resource]
    let groups: [[Step]]

    var uses: [Use] {
        let steps = groups.enumerated().flatMap { number, group in group.map { (group: number, step: $0) } }
        return steps.enumerated().reduce(into: Array(repeating: Use(), count: resources.count)) { uses, entry in
            let (number, (group, step)) = entry
            step.touches.filter { uses.indices.contains($0.place) }.forEach { place, access, usage in
                let known = uses[place]
                let first = known.first ?? (group, number)
                uses[place] = Use(
                    first: first, last: group, usage: known.usage.union(usage), isWritten: known.isWritten || access != .read,
                    needsContent: known.needsContent || (first.step == number && access != .written))
            }
        }
    }
}

// --- [ASKING] --------------------------------------------------------------------------

@safe struct PlanStorage: ~Copyable {
    private let bytes: UnsafeMutableRawBufferPointer

    init(count: Int = 1 << 15) { unsafe bytes = .allocate(byteCount: count, alignment: 16) }

    deinit { unsafe bytes.deallocate() }

    var statement: PlanStatement { unsafe PlanStatement(bytes.load(as: scheduling_plan.self)) }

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

extension RenderingError {
    package init(_ refusal: scheduling_refusal) {
        let (limits, value, row) = unsafe (refusal.least...refusal.most, refusal.value, refusal.row)
        self =
            switch unsafe refusal.control.map({ unsafe String(cString: $0) }) {
            case let control?: .refused(Refusal(.outside(limits), at: row == 0 ? control : "\(control)[\(row - 1)]", stating: "\(value) lies outside \(limits.lowerBound) to \(limits.upperBound)"))
            case nil: .unavailable(.plan)
            }
    }
}

// --- [DECODING] ------------------------------------------------------------------------

@unsafe private func listed<Item, Value>(_ first: UnsafePointer<Item>?, _ count: Int, _ decode: (Item) -> Value) -> [Value] {
    unsafe UnsafeBufferPointer(start: first, count: first == nil ? 0 : count).map(decode)
}

private func index(counted: UInt32) -> Int? { counted == 0 ? nil : Int(counted) - 1 }

extension PlanStatement {
    fileprivate init(_ plan: scheduling_plan) {
        resources = unsafe listed(plan.resources, plan.resource_count, Resource.init)
        groups = unsafe listed(plan.passes, plan.pass_count, Step.init).reduce(into: []) { groups, step in
            switch groups.last {
            case let group? where step.joins(group): groups[groups.endIndex - 1].append(step)
            default: groups.append([step])
            }
        }
    }
}

extension PlanStatement.Resource {
    fileprivate init(_ stated: scheduling_resource) {
        unsafe (source, role, pair, identity, isZeroed) = (stated.source, stated.role, stated.pair, stated.identity, stated.zeroed != 0)
        content = unsafe PlanContent(stated)
        made = unsafe stated.made.map { unsafe PlanStatement($0.pointee) }
    }
}

extension PlanContent {
    fileprivate init(_ stated: scheduling_resource) {
        kind = unsafe stated.kind
        format = unsafe MTLPixelFormat(rawValue: UInt(stated.format.rawValue)) ?? .invalid
        extent = unsafe SIMD3(Int(stated.extent.0), Int(stated.extent.1), Int(stated.extent.2))
        levels = unsafe max(Int(stated.levels), 1)
        bytes = unsafe Int(clamping: stated.bytes)
    }
}

extension PlanStatement.Argument {
    fileprivate init(_ stated: scheduling_argument) {
        unsafe (slot, stage, access) = (Int(stated.slot), stated.stage, stated.access)
        let part = unsafe index(counted: stated.resource).map { place in unsafe PlanStatement.Part(place: place, level: Int(stated.level), plane: Int(stated.plane)) }
        let offset = unsafe Int(clamping: stated.offset)
        value =
            switch unsafe stated.kind {
            case .texture: .texture(part)
            case .buffer: .buffer(place: part?.place, offset: offset)
            case .handle: .handle(part, offset: offset)
            case .memory: .memory(unsafe Int(clamping: stated.size))
            case .record: .record(unsafe Array(UnsafeRawBufferPointer(start: stated.bytes, count: stated.bytes == nil ? 0 : Int(clamping: stated.size))))
            }
    }
}

extension PlanStatement.Target {
    fileprivate init(_ stated: scheduling_target) {
        part = PlanStatement.Part(place: index(counted: stated.resource) ?? .max, level: max(Int(stated.level), 1), plane: max(Int(stated.plane), 1))
        access = stated.access
        clear = MTLClearColorMake(Double(stated.clear.x), Double(stated.clear.y), Double(stated.clear.z), Double(stated.clear.w))
        blend =
            switch stated.blend {
            case .replaced: .disabled
            case .over: .premultipliedAlpha
            case .added: .additive
            case .multiplied: .multiplied
            }
    }
}

extension PlanStatement.Draw {
    fileprivate init(_ stated: scheduling_draw) {
        vertex = unsafe String(cString: stated.vertex)
        object = unsafe stated.object.map { unsafe String(cString: $0) }
        colors = unsafe listed(stated.targets, stated.target_count, PlanStatement.Target.init)
        depth = unsafe stated.depth.map { unsafe PlanStatement.Target($0.pointee) }
        primitive = unsafe stated.primitive
        compare = unsafe MTLCompareFunction(rawValue: UInt(stated.comparison.rawValue)) ?? .always
    }
}

extension PlanStatement.Step {
    fileprivate init(_ stated: scheduling_pass) {
        function = unsafe String(cString: stated.function)
        linkage = unsafe FunctionLinkage(listed(stated.linked, stated.linked_count) { unsafe String(cString: $0) }, chain: stated.chain.map { unsafe FunctionLinkage.Chain($0.pointee) })
        constants = unsafe FunctionConstants(Dictionary(listed(stated.constants, stated.constant_count) { (Int($0.index), FunctionConstantValue($0)) }) { _, last in last })
        arguments = unsafe listed(stated.arguments, stated.argument_count, PlanStatement.Argument.init)
        draw = unsafe stated.draw.map { unsafe PlanStatement.Draw($0.pointee) }
        grid = unsafe MTLSize(width: Int(stated.grid.0), height: Int(stated.grid.1), depth: Int(stated.grid.2))
        origin = unsafe SIMD3(stated.origin.0, stated.origin.1, stated.origin.2)
        unit = unsafe stated.unit
        group = unsafe stated.group.0 == 0 ? nil : MTLSize(width: Int(stated.group.0), height: max(Int(stated.group.1), 1), depth: max(Int(stated.group.2), 1))
        cut = unsafe stated.cut
        weight = unsafe stated.weight > 0 ? Double(stated.weight) : 1
        counted = unsafe index(counted: stated.counted).map { unsafe ($0, Int(clamping: stated.counted_offset)) }
    }
}

extension FunctionLinkage.Chain {
    fileprivate init(_ stated: scheduling_chain) {
        unsafe self.init(
            name: String(cString: stated.name), steps: listed(stated.steps, stated.step_count) { unsafe String(cString: $0) }, advance: stated.advance.map { unsafe String(cString: $0) },
            inputs: Int(stated.inputs))
    }
}

extension FunctionConstantValue {
    fileprivate init(_ stated: scheduling_constant) {
        self =
            switch stated.type {
            case .float: .float(Float(bitPattern: stated.value))
            case .int: .int32(Int32(bitPattern: stated.value))
            case .uint: .uint32(stated.value)
            case .bool: .bool(stated.value != 0)
            }
    }
}

extension scheduling_access {
    fileprivate var usage: MTLTextureUsage {
        switch self {
        case .read: .shaderRead
        case .written: .shaderWrite
        case .updated: [.shaderRead, .shaderWrite]
        }
    }
}
