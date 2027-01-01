internal import Algorithms
internal import Containers
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
internal import SchedulingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.package) package struct VectorRibbons: Sendable {
    @MemberwiseInit(.package) package struct Stroke: Sendable {
        package var width: Float
        package var style: VectorStrokeStyle = .standard
        package var softness: Float = 0
        package var sketch: vector_sketch? = nil
        package var medium: vector_medium? = nil
    }

    @MemberwiseInit(.package) package struct Joined: Sendable {
        package var paths: Pass.Argument
        package var joints: Pass.Argument
        package var distances: Pass.Argument
    }

    @MemberwiseInit(.package) package struct Slice: Sendable {
        package var ribbons: Pass.Argument
        package var grid: Pass.MeshGrid
        package var pieces: (longest: Int, total: Int)? = nil
        package var measured: (@Sendable (_ row: Int) -> (pieces: Int, stroke: Int, beneath: Int?))? = nil
    }

    package struct Layers: Sendable {
        static let groupPieces = Int(vector_ribbon_group_pieces)
        static let groupLimit = Int(vector_ribbon_group_limit)

        let count: Int
        let tips: Int

        package init(_ strokes: [Stroke], beneath halos: [Stroke], gathers: Bool) {
            let passes = strokes.lazy.compactMap(\.sketch?.passes).max() ?? 0
            count = Int(vector_ribbon.layerCount(passes: passes, halo: !halos.isEmpty, gathers: gathers))
            tips = chain(strokes, halos).lazy.map { stroke in stroke.style.start.isPointed ? 2 : stroke.style.end.isPointed ? 1 : 0 }.max() ?? 0
        }

        package var maximumPieces: Int { Self.groupPieces * (Self.groupLimit / count) - tips }

        func ranges(over pieces: Int, of row: Int) -> [[vector_ribbon_range]] {
            let groups = (pieces + tips - 1) / Self.groupPieces + 1
            return (0..<count).map { layer in stride(from: 0, to: groups, by: Self.groupLimit).map { group in vector_ribbon_range(ribbon: UInt32(row), first_group: UInt32(layer * groups + group)) } }
        }

        func room(for rows: Int, holding pieces: Int) -> (draws: Int, ranges: Int) {
            let long = min(rows, pieces / (maximumPieces + 1))
            return (draws: 1 + long * (count + 1), ranges: rows + long * (count - 1) + count * ((pieces + tips * long) / (Self.groupPieces * Self.groupLimit)))
        }
    }

    package var strokes: [Stroke]
    package var paints: [SIMD4<Float>] = []
    package var painted: Pass.Argument? = nil
    package var joined: Joined
    package var view: vector_ribbon_view
    package var page: vector_page = vector_page()
    package var heights: (any MTLTexture)? = nil
    package var gathers: Bool = false
    package var hasHalos: Bool = true
    package var colored: Bool = false
    package var blend: PipelineBlendMode = .premultipliedAlpha

    private var isInked: Bool { strokes.contains { stroke in stroke.medium != nil } }
    private var isSketched: Bool { strokes.contains { stroke in stroke.sketch != nil } }
}

extension VectorRibbons {

    // --- [DRAWING]

    package func pass(_ slices: [Slice], into target: any MTLTexture, load: MTLLoadAction = .load, label: String, graph: inout PassGraph) throws(RenderingError) -> Pass {
        try RenderingError.require(graph.commandQueue.device === target.device, .sameDevice)
        try RenderingError.requireCompatible([heights].compactMap(\.self), target)
        try RenderingError.require(heights?.allows(.shaderRead) != false, .textureUsage(.shaderRead))
        switch slices.first {
        case nil: return .render(into: target, load: load, label: label)
        case .some: break
        }
        return .recorded(label, filling: target) { graph throws(RenderingError) in
            let columns = try columns(in: &graph)
            let recorded = try passes(slices, sharing: columns, into: target, load: load, label: label, graph: &graph)
            try graph.encode(recorded)
        }
    }

    func columns(in graph: inout PassGraph) throws(RenderingError) -> [Pass.Binding: Pass.Argument] {
        let (pens, dashes, stations) = try VectorStroke.columns(of: strokes.map { stroke in VectorStroke(width: stroke.width, style: stroke.style) })
        let inks = paints.map { color in vector_paint().with { paint in paint.tint = color } }
        var columns: [Pass.Binding: Pass.Argument] = [
            .slot(.paths): joined.paths, .slot(.joints): joined.joints, .slot(.distances): joined.distances, .slot(.strokes): .array(pens), .slot(.view): .value(view),
            .slot(.paints): painted ?? .array(inks), .slot(.dashes): .array(dashes.isEmpty ? [0] : dashes), .slot(.stations): .array(stations.isEmpty ? [vector_station()] : stations),
            .slot(.softness): .array(strokes.map(\.softness))
        ]
        columns[.slot(.sketches)] = isSketched ? .array(strokes.map { stroke in (stroke.sketch ?? .once).held }) : nil
        columns[.slot(.media)] = isInked ? .array(strokes.map { stroke in (stroke.medium ?? .even).held }) : nil
        columns[.slot(.page)] = isInked ? .value(page) : nil
        columns[.texture(0)] = isInked ? .texture(heights) : nil
        return try columns.mapValues { column throws(RenderingError) in try column.uploaded(in: &graph) }
    }

    func passes(
        _ slices: [Slice], from first: Int = 0, sharing columns: [Pass.Binding: Pass.Argument], into target: any MTLTexture, load: MTLLoadAction, label: String, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let widest = Layers(strokes, beneath: hasHalos ? strokes : [], gathers: gathers)
        let columns = columns.filter { slot, _ in colored || slot != .slot(.softness) }
        let drawn = try slices.map { slice throws(RenderingError) -> (preparations: [Pass], commands: [Pass.RenderCommand]) in
            let ribbons = try slice.ribbons.uploaded(in: &graph)
            let shared = columns.merging([.slot(.ribbons): ribbons]) { _, rows in rows }
            let whole = [command(slice.grid, sharing: shared)]
            switch (slice.grid, ribbons) {
            case (.indirect(let arguments, let offset), .buffer(let rows, let start, let length, _, _, _, _)):
                try RenderingError.require(graph.commandQueue.device.supportsFamily(.apple9), .deviceFamily(.apple9))
                try RenderingError.require(rows.device === graph.commandQueue.device && arguments.device === rows.device, .sameDevice)
                let bytes = try rows.region(offset: start, length: length).count
                let (count, tail) = bytes.quotientAndRemainder(dividingBy: MemoryLayout<vector_ribbon>.stride)
                try RenderingError.require(tail == 0 && first == 0 && start.isMultiple(of: MemoryLayout<vector_ribbon>.alignment) && offset.isMultiple(of: MemoryLayout<UInt32>.alignment), .region)
                _ = try arguments.region(offset: offset, length: 3 * MemoryLayout<UInt32>.stride)
                _ = try UInt32(rows: count)
                let drawn = Pass.Argument.buffer(arguments, offset: offset, length: MemoryLayout<UInt32>.stride)
                let room = try slice.pieces.flatMap { bound throws(RenderingError) -> (draws: Int, ranges: Int)? in
                    try RenderingError.require(bound.longest >= 0 && bound.longest <= bound.total, .parameters)
                    _ = try UInt32(rows: bound.total)
                    return count > 0 && bound.longest > widest.maximumPieces ? widest.room(for: count, holding: bound.total) : nil
                }
                return try room.map { room throws(RenderingError) in try counted(drawn, of: count, in: room, layers: widest.count, sharing: shared, label: label, graph: &graph) } ?? (
                    [], count > 0 ? whole : []
                )
            case (.threads(let size), _), (.threadgroups(let size), _):
                try RenderingError.require(first >= 0 && first <= size.width && size.height == 1 && size.depth == 1, .parameters)
                _ = try UInt32(rows: size.width)
                let draws = slice.measured.flatMap { measured in ranges(of: first..<size.width, by: measured) }
                return ([], try draws.map { draws throws(RenderingError) in try listed(draws, sharing: shared, graph: &graph) } ?? (first < size.width ? whole : []))
            case (.indirect, _): throw .unmet(.parameters)
            }
        }
        let commands = drawn.flatMap(\.commands)
        switch commands.first {
        case nil: return [.render(into: target, load: load, label: label)]
        case .some: break
        }
        let mark = MTLTextureDescriptor.plane(.r16Float, over: target.extent, usage: .renderTarget)
        mark.storageMode = .memoryless
        let descriptor = MTL4RenderPassDescriptor.color(target, load: load)
        descriptor.colorAttachments[1]?.texture = try gathers ? graph.texture(mark, label: label) : nil
        descriptor.colorAttachments[1]?.loadAction = gathers ? .clear : .dontCare
        descriptor.colorAttachments[1]?.storeAction = .dontCare
        return drawn.flatMap(\.preparations) + [Pass.render(descriptor: descriptor, label: label) { commands }]
    }

    private func constants(_ choices: KeyValuePairs<vector_ribbon_constant, Bool>) -> [Int: FunctionConstantValue] {
        Dictionary(uniqueKeysWithValues: choices.map { constant, isHeld in (Int(constant.rawValue), .bool(isHeld)) })
    }

    private func command(_ grid: Pass.MeshGrid, taking part: (ranges: Pass.Argument, dispatch: Pass.Argument)? = nil, sharing shared: [Pass.Binding: Pass.Argument]) -> Pass.RenderCommand {
        let shader = Pass.RenderShader.mesh(
            "vector_ribbon_mesh", object: "vector_ribbon_object", fragment: "vector_ribbon_fragment", library: .bundle(VectorScene.shaders),
            constants: constants([.gathers: gathers, .sketched: isSketched, .colored: colored, .inked: isInked, .ranged: part != nil]), blendModes: [gathers ? .disabled : blend])
        let taken: [Pass.Binding: Pass.Argument?] = [.slot(.ranges): part?.ranges, .slot(.dispatch): part?.dispatch]
        return .mesh(
            shader, grid, meshThreads: MTLSize(width: Layers.groupPieces, height: 1, depth: 1), objectThreads: MTLSize(width: 1, height: 1, depth: 1), objectBindings: taken.compactMapValues(\.self),
            sharedBindings: shared)
    }

    // --- [LONG_ROWS]

    func ranges(of rows: Range<Int>, by measured: (_ row: Int) -> (pieces: Int, stroke: Int, beneath: Int?)) -> [[vector_ribbon_range]]? {
        let works = rows.compactMap { row -> (row: Int, pieces: Int, layers: Layers)? in
            switch measured(row) {
            case (let pieces, let stroke, let beneath) where pieces > 0 && pieces <= UInt32.max && UInt32(exactly: row) != nil && strokes.indices.contains(stroke):
                let halos: [Stroke] = beneath.flatMap { halo in strokes.indices.contains(halo) ? [strokes[halo]] : nil } ?? []
                return beneath == nil || !halos.isEmpty ? (row, pieces, Layers([strokes[stroke]], beneath: halos, gathers: gathers)) : nil
            default: return nil
            }
        }
        let whole = rows.lowerBound == 0 && works.count == rows.count && works.allSatisfy { work in work.pieces <= work.layers.maximumPieces }
        return whole
            ? nil
            : works.chunked(on: { work in work.pieces <= work.layers.maximumPieces }).flatMap { fits, run -> [[vector_ribbon_range]] in
                fits ? [run.map { work in vector_ribbon_range(ribbon: UInt32(work.row), first_group: 0) }] : run.flatMap { work in work.layers.ranges(over: work.pieces, of: work.row) }
            }
    }

    private func listed(_ draws: [[vector_ribbon_range]], sharing shared: [Pass.Binding: Pass.Argument], graph: inout PassGraph) throws(RenderingError) -> [Pass.RenderCommand] {
        let listed = draws.flatMap(\.self)
        _ = try UInt32(rows: listed.count)
        let ranges = try Pass.Argument.array(listed).uploaded(in: &graph)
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
        let slab = RecordArena.aligned(sums)
        let limit = graph.commandQueue.device.maxBufferLength
        try RenderingError.require(slab * 5 <= limit, .capacity(slab * 5, limit: limit))
        let (ranges, dispatches) = try (graph.buffer(of: vector_ribbon_range.self, count: room.ranges, label: label), graph.buffer(of: vector_ribbon_dispatch.self, count: room.draws, label: label))
        let styled: [Pass.Binding] = [.slot(.ribbons), .slot(.strokes), .slot(.sketches)]
        let read = shared.filter { slot, _ in styled.contains(slot) }
        let (held, stride) = (constants([.gathers: gathers, .sketched: isSketched]), MemoryLayout<vector_ribbon_dispatch>.stride)
        let work = Pass.transient(bytes: slab * 5, label: label) { scratch in
            func kernel(_ name: String, over count: Int, _ arguments: [vector_ribbon_slot: Pass.Argument]) -> Pass {
                let bindings = read.merging(arguments.map { slot, argument in (Pass.Binding.slot(slot), argument) }) { _, own in own }
                return Pass(name, bindings: bindings, library: .bundle(VectorScene.shaders), constants: held, grid: .threads(MTLSize(width: count, height: 1, depth: 1)))
            }
            func summed(_ index: Int, places: Bool) -> Pass {
                let reading: [scheduling_sum_role: Pass.Plan.Resource?] = [.values: .buffer(scratch, offset: slab * index, length: values)]
                var writing: [scheduling_sum_role: Pass.Plan.Resource] = [.sums: .buffer(scratch, offset: slab * (index + 2), length: sums)]
                writing[.places] = places ? .buffer(scratch, offset: slab * 4, length: values) : nil
                return .plan(Pass.Plan(unsafe scheduling_sum_plan, scheduling_sum(capacity: UInt32(rows)), size: .one, reading: reading, writing: writing, library: .rendering))
            }
            let capacity = Pass.Argument.value(UInt32(rows))
            let rangeSums = Pass.Argument.buffer(scratch, offset: slab * 2, length: sums)
            return [
                kernel("vector_ribbon_counts", over: rows, [.drawn: drawn, .counts: .buffer(scratch, length: values), .flags: .buffer(scratch, offset: slab, length: values)]),
                summed(0, places: false), summed(1, places: true), kernel("vector_ribbon_ranges", over: room.ranges, [.capacity: capacity, .range_sums: rangeSums, .ranges: .buffer(ranges)]),
                kernel(
                    "vector_ribbon_dispatches", over: room.draws,
                    [
                        .capacity: capacity, .layers: .value(UInt32(layers)), .range_sums: rangeSums, .flag_sums: .buffer(scratch, offset: slab * 3, length: sums),
                        .places: .buffer(scratch, offset: slab * 4, length: values), .dispatch: .buffer(dispatches)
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

extension vector_sketch {
    public static let once = Self(passes: 1, overshoot: 0, wobble: 0, wavelength: 0, end_pressure: 1, pressing: 1, fading: 0, fading_reach: 0, seed: 0)
    public static let pencil = Self(passes: 2, overshoot: 4, wobble: 0.6, wavelength: 1, end_pressure: 0.6, pressing: 1, fading: 0, fading_reach: 0, seed: 83)
}

extension vector_ribbon_view {
    package init(over extent: SIMD2<Float>, scale: Float = 1, nearest: Float = 0x1p-20) {
        let span: SIMD2<Float> = SIMD2(repeating: 2 * scale) / extent
        self.init(transform: packed_float4x4(rows: (SIMD4(span.x, 0, 0, 0), SIMD4(0, -span.y, 0, 0), .zero, SIMD4(-1, 1, 0, 1))), extent: extent, scale: scale, nearest: nearest, moving: 0)
    }
}

extension vector_medium { fileprivate static let even = Self().with { medium in (medium.compliance, medium.response, medium.pigment) = (1_000, 0.01, 1) } }

extension Pass.Argument {
    func uploaded(in graph: inout PassGraph) throws(RenderingError) -> Self {
        switch self {
        case .bytes(let bytes, let layout, let accesses, let samplers):
            let slice = try graph.scratch.allocate(bytes.span, alignment: RecordArena.alignment)
            return .buffer(slice.buffer, offset: slice.offset, length: slice.byteCount, layout: layout, accesses: accesses, samplers: samplers)
        default: return self
        }
    }
}

extension Pass.Binding { fileprivate static func slot(_ slot: vector_ribbon_slot) -> Self { .buffer(Int(slot.rawValue)) } }
