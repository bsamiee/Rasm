internal import Algorithms
internal import Containers
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import SchedulingLayout
public import ShadingLayout
public import VectorLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct VectorRibbons: Sendable {
    public enum Output: Sendable { case color, motion }

    @MemberwiseInit(.public) public struct Stroke: Sendable {
        public var width: Float
        public var style: VectorStrokeStyle = .standard
        public var softness: Float = 0
        public var sketch: vector_sketch? = nil
        public var medium: vector_medium? = nil
    }

    @MemberwiseInit(.public) public struct Joined: Sendable {
        public var paths: Pass.Argument
        public var joints: Pass.Argument
        public var distances: Pass.Argument
    }

    @MemberwiseInit(.public) public struct Slice: Sendable {
        public var ribbons: Pass.Argument
        public var grid: Pass.MeshGrid
        public var pieces: (longest: Int, total: Int)? = nil
        public var measured: (@Sendable (_ row: Int) -> (pieces: Int, stroke: Int, beneath: Int?))? = nil
    }

    public struct Layers: Sendable {
        static let groupPieces = Int(vector_ribbon_group_pieces)
        static let groupLimit = Int(vector_ribbon_group_limit)

        let count: Int
        let tips: Int

        public init(_ strokes: some Collection<Stroke>, beneath halos: some Collection<Stroke>, gathers: Bool) {
            let passes = strokes.lazy.compactMap(\.sketch?.passes).max() ?? 0
            count = Int(vector_ribbon.layerCount(passes: passes, halo: !halos.isEmpty, gathers: gathers))
            tips = chain(strokes, halos).lazy.map { stroke in stroke.style.start.isPointed ? 2 : stroke.style.end.isPointed ? 1 : 0 }.max() ?? 0
        }

        public var maximumPieces: Int { Self.groupPieces * (Self.groupLimit / count) - tips }

        func ranges(over pieces: Int, of row: Int) -> [[vector_ribbon_range]] {
            let groups = (pieces + tips - 1) / Self.groupPieces + 1
            return (0..<count).map { layer in stride(from: 0, to: groups, by: Self.groupLimit).map { group in vector_ribbon_range(ribbon: UInt32(row), first_group: UInt32(layer * groups + group)) } }
        }

        func room(for rows: Int, holding pieces: Int) -> (draws: Int, ranges: Int) {
            let long = min(rows, pieces / (maximumPieces + 1))
            return (draws: 1 + long * (count + 1), ranges: rows + long * (count - 1) + count * ((pieces + tips * long) / (Self.groupPieces * Self.groupLimit)))
        }
    }

    public var strokes: [Stroke]
    public var paints: [SIMD4<Float>] = []
    public var painted: Pass.Argument? = nil
    public var joined: Joined
    public var view: vector_ribbon_view
    public var page: vector_page = vector_page()
    public var heights: (any MTLTexture)? = nil
    public var gathers: Bool = false
    public var hasHalos: Bool = true
    public var colored: Bool = false
    public var blend: PipelineBlendMode = .premultipliedAlpha
    public var output: Output = .color
    public var identities: (texture: any MTLTexture, load: MTLLoadAction)? = nil

    private var gathersInk: Bool { gathers && output == .color }
}

extension VectorRibbons {

    // --- [DRAWING]

    public func pass(_ slices: [Slice], into target: any MTLTexture, load: MTLLoadAction = .load, label: String, graph: inout PassGraph) throws(RenderingError) -> Pass {
        let paper = !slices.isEmpty && strokes.contains { $0.medium != nil } ? heights : nil
        try output.require(target, heights: paper, identities: identities?.texture, on: graph.commandQueue.device)
        return slices.isEmpty
            ? Self.render(into: target, load: load, identities: identities, label: label)
            : .recorded(label, filling: target) { graph throws(RenderingError) in
                let columns = try columns(in: &graph)
                let recorded = try passes(slices, sharing: columns, into: target, load: load, label: label, graph: &graph)
                try graph.encode(recorded)
            }
    }

    func columns(in graph: inout PassGraph) throws(RenderingError) -> [Pass.Binding: Pass.Argument] {
        let (pens, dashes, stations) = try VectorStroke.columns(of: strokes.map { stroke in VectorStroke(width: stroke.width, style: stroke.style) })
        let isInked = strokes.contains { $0.medium != nil }
        try (isInked ? page : nil)?.requireGeometry()
        var columns: [Pass.Binding: Pass.Argument] = [
            .slot(.paths): try joined.paths.uploaded(in: &graph), .slot(.joints): try joined.joints.uploaded(in: &graph), .slot(.distances): try joined.distances.uploaded(in: &graph),
            .slot(.strokes): try .uploading(pens.span, in: &graph), .slot(.view): try .uploading(Span(ofOne: view), in: &graph), .slot(.dashes): try .uploading(dashes.span, whenEmpty: 0, in: &graph),
            .slot(.stations): try .uploading(stations.span, whenEmpty: vector_station(), in: &graph)
        ]
        columns[.slot(.paints)] =
            switch painted {
            case let painted?: try painted.uploaded(in: &graph)
            case nil: try .uploading(paints.map { color in vector_paint().with { paint in paint.tint = color } }.span, in: &graph)
            }
        columns[.slot(.softness)] = try colored ? .uploading(strokes.map(\.softness).span, in: &graph) : nil
        columns[.slot(.sketches)] = try strokes.contains { $0.sketch != nil } ? .uploading(strokes.map { stroke in (stroke.sketch ?? .once).held }.span, in: &graph) : nil
        columns[.slot(.media)] = try isInked ? .uploading(strokes.map { stroke in (stroke.medium ?? .even).held }.span, in: &graph) : nil
        columns[.slot(.page)] = try isInked ? .uploading(Span(ofOne: page), in: &graph) : nil
        columns[.texture(0)] = isInked ? .texture(heights) : nil
        return columns
    }

    func passes(
        _ slices: [Slice], sharing columns: [Pass.Binding: Pass.Argument], inked: Bool = true, into target: any MTLTexture, load: MTLLoadAction, label: String, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        lazy var widest = Layers(strokes, beneath: hasHalos ? strokes : [], gathers: gathersInk)
        let drawn = try slices.map { slice throws(RenderingError) -> (preparations: [Pass], commands: [Pass.RenderCommand]) in
            let ribbons = try slice.ribbons.uploaded(in: &graph)
            var shared = columns
            shared[.slot(.ribbons)] = ribbons
            shared[.slot(.softness)] = colored ? columns[.slot(.softness)] : nil
            shared[.slot(.media)] = inked ? columns[.slot(.media)] : nil
            shared[.slot(.page)] = inked ? columns[.slot(.page)] : nil
            shared[.texture(0)] = inked ? columns[.texture(0)] : nil
            func whole() -> [Pass.RenderCommand] { [command(slice.grid, sharing: shared)] }
            let table: Range<Int>
            switch ribbons {
            case .buffer(let buffer, let start, let length, _, _, _, _):
                try RenderingError.require(buffer.device === graph.commandQueue.device, .sameDevice)
                table = try buffer.region(offset: start, length: length)
            default: throw .unmet(.parameters)
            }
            try RenderingError.require(table.lowerBound.isMultiple(of: MemoryLayout<vector_ribbon>.alignment), .region)
            let (count, tail) = table.count.quotientAndRemainder(dividingBy: MemoryLayout<vector_ribbon>.stride)
            switch slice.grid {
            case .indirect(let arguments, let offset):
                try RenderingError.require(graph.commandQueue.device.supportsFamily(.apple9), .deviceFamily(.apple9))
                try RenderingError.require(arguments.device === graph.commandQueue.device, .sameDevice)
                try RenderingError.require(tail == 0 && offset.isMultiple(of: MemoryLayout<MTLDispatchThreadgroupsIndirectArguments>.alignment), .region)
                _ = try arguments.region(offset: offset, length: MemoryLayout<MTLDispatchThreadgroupsIndirectArguments>.size)
                _ = try UInt32(rows: count)
                let drawn = Pass.Argument.buffer(arguments, offset: offset, length: MemoryLayout<UInt32>.stride)
                let room = try slice.pieces.flatMap { bound throws(RenderingError) -> (draws: Int, ranges: Int)? in
                    try RenderingError.require(bound.longest >= 0 && bound.longest <= bound.total, .parameters)
                    _ = try UInt32(rows: bound.total)
                    return count > 0 && bound.longest > widest.maximumPieces ? widest.room(for: count, holding: bound.total) : nil
                }
                return try room.map { room throws(RenderingError) in try counted(drawn, of: count, in: room, layers: widest.count, sharing: shared, label: label, graph: &graph) } ?? (
                    [], count > 0 ? whole() : []
                )
            case .threads(let size), .threadgroups(let size):
                try RenderingError.require(size.height == 1 && size.depth == 1, .parameters)
                try RenderingError.require(size.width <= count, .region)
                _ = try UInt32(rows: size.width)
                let draws = slice.measured.flatMap { measured in ranges(of: 0..<size.width, by: measured) }
                return ([], try draws.map { draws throws(RenderingError) in try listed(draws, sharing: shared, graph: &graph) } ?? (size.width > 0 ? whole() : []))
            }
        }
        let commands = drawn.flatMap(\.commands)
        let render = Self.render(into: target, load: load, identities: identities, gathers: gathersInk, label: label, commands: commands)
        return drawn.flatMap(\.preparations) + [render]
    }

    static func render(
        into target: any MTLTexture, load: MTLLoadAction, identities: (texture: any MTLTexture, load: MTLLoadAction)?, gathers: Bool = false, label: String, commands: [Pass.RenderCommand] = []
    ) -> Pass {
        @Sendable func draw(_ coverage: (any MTLTexture)?) -> Pass {
            let descriptor = MTL4RenderPassDescriptor.color(target, load: load)
            descriptor.colorAttachments[1]?.texture = coverage
            descriptor.colorAttachments[1]?.loadAction = coverage == nil ? .dontCare : .clear
            descriptor.colorAttachments[1]?.storeAction = .dontCare
            descriptor.colorAttachments[2]?.texture = identities?.texture
            descriptor.colorAttachments[2]?.loadAction = identities?.load ?? .dontCare
            descriptor.colorAttachments[2]?.storeAction = identities == nil ? .dontCare : .store
            return Pass.render(descriptor: descriptor, label: label) { commands }
        }
        func gathered() -> Pass {
            let mark = MTLTextureDescriptor.plane(.r16Float, over: target.extent, usage: .renderTarget)
            mark.storageMode = .memoryless
            return .transient(mark, label: label) { coverage in draw(coverage) }
        }
        return gathers && !commands.isEmpty ? gathered() : draw(nil)
    }

    private func constants(_ choices: KeyValuePairs<vector_ribbon_constant, Bool>) -> [Int: FunctionConstantValue] {
        Dictionary(uniqueKeysWithValues: choices.map { constant, isHeld in (Int(constant.rawValue), .bool(isHeld)) })
    }

    private func command(_ grid: Pass.MeshGrid, taking part: (ranges: Pass.Argument, dispatch: Pass.Argument)? = nil, sharing shared: [Pass.Binding: Pass.Argument]) -> Pass.RenderCommand {
        let sketched = shared[.slot(.sketches)] != nil
        let inked = shared[.slot(.media)] != nil
        let shader = Pass.RenderShader.mesh(
            "vector_ribbon_mesh", object: "vector_ribbon_object", fragment: "vector_ribbon_fragment", library: .bundle(VectorScene.shaders),
            constants: constants([.gathers: gathersInk, .identified: identities != nil, .moves: output == .motion, .sketched: sketched, .colored: colored, .inked: inked, .ranged: part != nil]),
            blendModes: [gathersInk || output == .motion ? .disabled : blend, .disabled, .disabled])
        let taken: [Pass.Binding: Pass.Argument?] = [.slot(.ranges): part?.ranges, .slot(.dispatch): part?.dispatch]
        return .mesh(
            shader, grid, meshThreads: MTLSize(width: Layers.groupPieces, height: 1, depth: 1), objectThreads: MTLSize(width: 1, height: 1, depth: 1), objectBindings: taken.compactMapValues(\.self),
            sharedBindings: shared)
    }

    // --- [LONG_ROWS]

    func ranges(of rows: Range<Int>, by measured: (_ row: Int) -> (pieces: Int, stroke: Int, beneath: Int?)) -> [[vector_ribbon_range]]? {
        let works = rows.compactMap { row -> (row: Int, pieces: Int, layers: Layers)? in
            switch measured(row) {
            case (let pieces, let stroke, let beneath)
            where pieces > 0 && pieces <= UInt32.max && UInt32(exactly: row) != nil && strokes.indices.contains(stroke) && beneath.map(strokes.indices.contains) != false:
                let halos = beneath.map { strokes[$0...$0] } ?? strokes.prefix(0)
                return (row, pieces, Layers(strokes[stroke...stroke], beneath: halos, gathers: gathersInk))
            default: return nil
            }
        }
        let whole = rows.lowerBound == 0 && works.count == rows.count && works.allSatisfy { work in work.pieces <= work.layers.maximumPieces }
        return whole
            ? nil
            : works.lazy.chunked(on: { work in work.pieces <= work.layers.maximumPieces }).flatMap { fits, run -> [[vector_ribbon_range]] in
                fits ? [run.map { work in vector_ribbon_range(ribbon: UInt32(work.row), first_group: 0) }] : run.flatMap { work in work.layers.ranges(over: work.pieces, of: work.row) }
            }
    }

    private func listed(_ draws: [[vector_ribbon_range]], sharing shared: [Pass.Binding: Pass.Argument], graph: inout PassGraph) throws(RenderingError) -> [Pass.RenderCommand] {
        let listed = draws.flatMap(\.self)
        _ = try UInt32(rows: listed.count)
        let ranges = try Pass.Argument.uploading(listed.span, in: &graph)
        let starts = draws.lazy.reductions(0) { total, draw in total + draw.count }
        return zip(draws, starts).map { draw, first in
            let dispatch = vector_ribbon_dispatch(x: UInt32(draw.count), y: 1, z: 1, first_range: UInt32(first))
            let groups = MTLSize(width: draw.count, height: 1, depth: 1)
            return command(.threadgroups(groups), taking: (ranges: ranges, dispatch: .value(dispatch)), sharing: shared)
        }
    }

    private func counted(
        _ drawn: Pass.Argument, of rows: Int, in room: (draws: Int, ranges: Int), layers: Int, sharing shared: [Pass.Binding: Pass.Argument], label: String, graph: inout PassGraph
    ) throws(RenderingError) -> (preparations: [Pass], commands: [Pass.RenderCommand]) {
        _ = try UInt32(rows: room.draws)
        _ = try UInt32(rows: room.ranges)
        let values = rows * MemoryLayout<UInt32>.stride
        let sums = values + MemoryLayout<UInt32>.stride
        let flagOffset = RecordArena.aligned(values)
        let rangeSumOffset = flagOffset * 2
        let flagSumOffset = rangeSumOffset + RecordArena.aligned(sums)
        let bytes = flagSumOffset + sums
        let limit = graph.commandQueue.device.maxBufferLength
        try RenderingError.require(bytes <= limit, .capacity(bytes, limit: limit))
        let (ranges, dispatches) = try (graph.buffer(of: vector_ribbon_range.self, count: room.ranges, label: label), graph.buffer(of: vector_ribbon_dispatch.self, count: room.draws, label: label))
        let styled: [Pass.Binding] = [.slot(.ribbons), .slot(.strokes), .slot(.sketches)]
        let read = shared.filter { slot, _ in styled.contains(slot) }
        let (held, stride) = (constants([.gathers: gathersInk, .sketched: read[.slot(.sketches)] != nil]), MemoryLayout<vector_ribbon_dispatch>.stride)
        let work = Pass.transient(bytes: bytes, label: label) { scratch in
            func kernel(_ name: String, over count: Int, _ arguments: [vector_ribbon_slot: Pass.Argument]) -> Pass {
                let bindings = read.merging(arguments.map { slot, argument in (Pass.Binding.slot(slot), argument) }) { _, own in own }
                return Pass(name, bindings: bindings, library: .bundle(VectorScene.shaders), constants: held, grid: .threads(MTLSize(width: count, height: 1, depth: 1)))
            }
            func summed(_ source: Int, into destination: Int, keeping places: Pass.Plan.Resource? = nil) -> Pass {
                let reading: [scheduling_sum_role: Pass.Plan.Resource?] = [.values: .buffer(scratch, offset: source, length: values)]
                var writing: [scheduling_sum_role: Pass.Plan.Resource] = [.sums: .buffer(scratch, offset: destination, length: sums)]
                writing[.places] = places
                return .plan(Pass.Plan(unsafe scheduling_sum_plan, scheduling_sum(capacity: UInt32(rows)), size: .one, reading: reading, writing: writing, library: .rendering))
            }
            let capacity = Pass.Argument.value(UInt32(rows))
            let rangeSums = Pass.Argument.buffer(scratch, offset: rangeSumOffset, length: sums)
            return [
                kernel("vector_ribbon_counts", over: rows, [.drawn: drawn, .counts: .buffer(scratch, length: values), .flags: .buffer(scratch, offset: flagOffset, length: values)]),
                summed(0, into: rangeSumOffset), summed(flagOffset, into: flagSumOffset, keeping: .buffer(scratch, length: values)),
                kernel("vector_ribbon_ranges", over: room.ranges, [.capacity: capacity, .range_sums: rangeSums, .ranges: .buffer(ranges)]),
                kernel(
                    "vector_ribbon_dispatches", over: room.draws,
                    [
                        .capacity: capacity, .layers: .value(UInt32(layers)), .range_sums: rangeSums, .flag_sums: .buffer(scratch, offset: flagSumOffset, length: sums),
                        .places: .buffer(scratch, length: values), .dispatch: .buffer(dispatches)
                    ])
            ]
        }
        let commands = (0..<room.draws).map { slot -> Pass.RenderCommand in
            let dispatch = Pass.Argument.buffer(dispatches, offset: slot * stride, length: stride)
            return command(.indirect(arguments: dispatches, offset: slot * stride), taking: (ranges: .buffer(ranges), dispatch: dispatch), sharing: shared)
        }
        return (preparations: [work], commands: commands)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VectorRibbons.Output {
    func require(_ target: any MTLTexture, heights: (any MTLTexture)?, identities: (any MTLTexture)?, on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require(device === target.device, .sameDevice)
        let paper = [heights].compactMap(\.self)
        let names = [identities].compactMap(\.self)
        try RenderingError.requireMatchingExtent(names, target, sampling: paper)
        try RenderingError.requireDisjoint(names + paper, from: target)
        try RenderingError.require(heights?.allows(.shaderRead) != false, .textureUsage(.shaderRead))
        try RenderingError.require(heights?.pixelFormat.canFilter(on: device) != false, .parameters)
        switch identities {
        case let texture?:
            try RenderingError.require(texture.pixelFormat == .r32Uint, .pixelFormat(.r32Uint))
            try RenderingError.requireDisjoint(paper, from: texture)
        case nil: break
        }
        let layout = target.pixelFormat.layout
        let writable =
            switch (self, layout.component) {
            case (.color, _): layout.block.width == 1 && layout.block.height == 1
            case (.motion, .half), (.motion, .float), (.motion, .char), (.motion, .short): layout.channels >= 3
            default: false
            }
        try RenderingError.require(layout.sampled == .float && writable, .pixelFormat(target.pixelFormat))
    }
}

extension vector_sketch {
    public static let once = Self(passes: 1, overshoot: 0, wobble: 0, wavelength: 0, end_pressure: 1, pressing: 1, fading: 0, fading_reach: 0, seed: 0)
    public static let pencil = Self(passes: 2, overshoot: 4, wobble: 0.6, wavelength: 1, end_pressure: 0.6, pressing: 1, fading: 0, fading_reach: 0, seed: 83)
}

extension vector_ribbon_view {
    public static let defaultNearest: Float = 0x1p-20

    public init(viewing view: shading_camera_view, clip: simd_float4x4? = nil, nearest: Float = Self.defaultNearest) throws(RenderingError) {
        let lens = view.camera.lens
        let extent = SIMD2(Float(lens.width), Float(lens.height))
        let scale = extent.y / lens.size.y
        try RenderingError.require(extent.min() > 0 && scale > 0 && scale.isFinite && nearest.isFinite && nearest > 0, .parameters)
        let matrix: simd_float4x4
        switch clip {
        case let clip?:
            let (x, y, z, w) = clip.columns
            try RenderingError.require(x.isFinite && y.isFinite && z.isFinite && w.isFinite, .parameters)
            matrix = clip
        case nil: matrix = try view.clipFromScene
        }
        self.init(transform: packed_float4x4(rows: matrix.columns), extent: extent, scale: scale, nearest: nearest, moving: 1)
    }

    public init(over extent: SIMD2<Float>, scale: Float = 1, nearest: Float = Self.defaultNearest) {
        let span: SIMD2<Float> = SIMD2(repeating: 2 * scale) / extent
        self.init(transform: packed_float4x4(rows: (SIMD4(span.x, 0, 0, 0), SIMD4(0, -span.y, 0, 0), .zero, SIMD4(-1, 1, 0, 1))), extent: extent, scale: scale, nearest: nearest, moving: 0)
    }
}

extension vector_medium { fileprivate static let even = Self().with { medium in (medium.compliance, medium.response, medium.pigment) = (1_000, 0.01, 1) } }

extension Pass.Argument {
    static func uploading<Row: BitwiseCopyable>(_ rows: Span<Row>, whenEmpty fallback: Row? = nil, in graph: inout PassGraph) throws(RenderingError) -> Self {
        let slice =
            switch fallback {
            case let row? where rows.isEmpty: try graph.scratch.allocate(row, alignment: RecordArena.alignment)
            default: try graph.scratch.allocate(rows, alignment: RecordArena.alignment)
            }
        return .buffer(slice.buffer, offset: slice.offset, length: slice.byteCount, layout: RecordLayout(of: Row.self))
    }

    fileprivate func uploaded(in graph: inout PassGraph) throws(RenderingError) -> Self {
        switch self {
        case .bytes(let bytes, let layout, let accesses, let samplers):
            let slice = try graph.scratch.allocate(bytes.span, alignment: RecordArena.alignment)
            return .buffer(slice.buffer, offset: slice.offset, length: slice.byteCount, layout: layout, accesses: accesses, samplers: samplers)
        default: return self
        }
    }
}

extension Pass.Binding { fileprivate static func slot(_ slot: vector_ribbon_slot) -> Self { .buffer(Int(slot.rawValue)) } }
