internal import Algorithms
internal import Containers
internal import Effects
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
public import Vector
public import VectorLayout
public import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportLines: Sendable {
    @MemberwiseInit(.public) public struct Pen: Equatable, Sendable {
        public var width: Float = 1
        public var color: SIMD4<Float> = SIMD4(0, 0, 0, 1)
        public var materials: [SIMD4<Float>] = []
        public var style: VectorStrokeStyle = VectorStrokeStyle(space: .pixels)
        public var sketch: vector_sketch? = nil
        public var medium: vector_medium? = nil

        fileprivate var isDrawing: Bool { style.space == .user || style.space == .drawing }

        fileprivate func scaled(across pixel: Float, of whole: SIMD2<Float>) -> Self {
            let factor: Float = isDrawing ? 1 : style.space == .pixels ? 1 / pixel : vector_stroke_length(value: 1, unit: style.space).pixelLength(in: whole)
            var pen = self
            (pen.width, pen.style) = (width * factor, style.scaled(by: factor))
            pen.style.space = isDrawing ? style.space : .pixels
            pen.sketch = sketch?.held.with { sketch in (sketch.overshoot, sketch.wobble) = (sketch.overshoot * factor, sketch.wobble * factor) }
            return pen
        }

        fileprivate func reach(in extent: SIMD2<Float>) -> Float { VectorStroke(width: width, style: style).margin(in: extent) + (sketch.map { sketch in sketch.overshoot + 4 * sketch.wobble } ?? 0) }
    }

    @MemberwiseInit(.public) public struct Rule: Equatable, Sendable {
        public var kinds: viewport_line_flags = .boundary
        public var visible: Pen? = Pen()
        public var hidden: Pen? = nil
        public var within: Pen? = nil
        public var halo: Pen? = nil

        fileprivate var pens: [Pen?] { [visible, hidden, within, halo] }
    }

    private struct Topology: Sendable {
        let record: viewport_topology
        let source: viewport_body
        let buffers: [any MTLBuffer]

        @unsafe func rows<Row: BitwiseCopyable>(in column: Int, count: Int) -> UnsafeBufferPointer<Row> {
            unsafe UnsafeBufferPointer(start: buffers[column].contents().assumingMemoryBound(to: Row.self), count: count)
        }
    }

    public var meshes: [ViewportMesh]
    private let topologies: [Topology]

    public init(_ drawings: [Self]) { (meshes, topologies) = (drawings.flatMap(\.meshes), drawings.flatMap(\.topologies)) }

    private init(_ mesh: ViewportMesh, by record: viewport_topology, in buffers: [any MTLBuffer]) {
        (meshes, topologies) = ([mesh], [Topology(record: record, source: mesh.columns, buffers: buffers)])
    }

    public init(_ lines: [[SIMD3<Float>]], from origin: SIMD3<Double> = .zero, on device: any MTLDevice) throws(RenderingError) {
        let (none, points) = (UInt32(viewport_none), lines.flatMap(\.self))
        let edges = zip(lines, lines.map(\.count).reductions(0, +)).flatMap { line, start -> [viewport_edge] in
            (start..<(start + line.count)).adjacentPairs().map { one, other in viewport_edge(ends: (UInt32(one), UInt32(other)), faces: (none, none)) }
        }
        try RenderingError.require(!edges.isEmpty && points.allSatisfy(\.isFinite), .parameters)
        let places = try device.buffer(copying: points.map { point in packed_float3(point) }.span, label: "Viewport.LinePoints")
        let connections = try device.buffer(copying: edges.span, label: "Viewport.LineEdges")
        try unsafe self.init(
            ViewportMesh(viewport_body(positions: places.gpuAddress), vertices: points.count, triangles: 0, materials: 0, largestSlot: 0, largestPart: 0, origin: origin, buffers: [places]),
            by: viewport_topology().with { row in (row.edges, row.drawn_edges) = (connections.gpuAddress, UInt32(edges.count)) }, in: [connections])
    }

    public init(of mesh: ViewportMesh, marking lines: [SIMD2<UInt32>] = [], attributes: [Float] = [], on device: any MTLDevice) throws(RenderingError) {
        let (body, corners, ends) = (mesh.columns, 3 * mesh.triangles, lines.flatMap { line in [line.x, line.y] })
        let room = corners + lines.count
        let isValued = [0, mesh.vertices].contains(attributes.count) && attributes.allSatisfy(\.isFinite)
        try RenderingError.require(room > 0 && ends.allSatisfy { end in end < mesh.vertices } && isValued, .parameters)
        try RenderingError.require(room < Int(UInt32.max), .capacity(room, limit: Int(UInt32.max) - 1))
        let edges = try device.buffer(of: viewport_edge.self, count: room, options: .storageModeShared, label: "Viewport.LineEdges")
        let sides = try device.buffer(of: UInt32.self, count: max(corners, 1), options: .storageModeShared, label: "Viewport.LineSides")
        let marks: (any MTLBuffer)? = try lines.isEmpty ? nil : device.buffer(of: UInt32.self, count: room, options: .storageModeShared, label: "Viewport.LineMarks")
        let values: (any MTLBuffer)? = try attributes.isEmpty ? nil : device.buffer(copying: attributes.span, label: "Viewport.LineAttributes")
        let counts = try RecordArena.with { arena throws(RenderingError) -> viewport_edge_counts in
            let source = try unsafe viewport_mesh(
                positions: mesh.rows(at: body.positions, count: mesh.vertices).baseAddress, triangles: mesh.rows(at: body.triangles, count: corners).baseAddress, lines: arena.buffer(ends),
                normals: mesh.rows(at: body.normals, count: body.by_vertex.contains(.normals) ? mesh.vertices : corners).baseAddress,
                slots: mesh.rows(at: body.slots, count: mesh.triangles).baseAddress, parts: mesh.rows(at: body.parts, count: mesh.triangles).baseAddress, vertex_count: UInt32(mesh.vertices),
                triangle_count: UInt32(mesh.triangles), line_count: UInt32(lines.count), by_vertex: body.by_vertex)
            return unsafe viewport_edges_write(
                arena.value(source), edges.contents().assumingMemoryBound(to: viewport_edge.self), sides.contents().assumingMemoryBound(to: UInt32.self),
                marks?.contents().assumingMemoryBound(to: UInt32.self))
        }
        try RenderingError.require(counts.written > 0, .parameters)
        let record = viewport_topology().with { row in
            (row.edges, row.sides, row.marks, row.attributes) = (edges.gpuAddress, sides.gpuAddress, marks?.gpuAddress ?? 0, values?.gpuAddress ?? 0)
            row.drawn_edges = counts.drawn
        }
        self.init(mesh, by: record, in: [edges, sides, marks, values].compactMap(\.self))
    }
}

// --- [ROOM]

extension ViewportLines {
    private struct Bounds {
        let low: SIMD2<Float>
        let high: SIMD2<Float>
        let inside: SIMD4<Float>
        let depth: Float

        func union(_ other: Self) -> Self { Self(low: simd_min(low, other.low), high: simd_max(high, other.high), inside: simd_max(inside, other.inside), depth: min(depth, other.depth)) }
    }

    private struct Window {
        static let rounding: Float = 0x1p-19

        let clip: simd_float4x4
        let sizes: SIMD4<Float>
        let extent: SIMD2<Float>
        let wide: SIMD2<Float>
        let aside: SIMD2<Float>
        let near: Float
        let eye: Float
        let spacing: Float

        init(of view: shading_camera_view, margin: Float, reach: Float, spacing: Float) throws(RenderingError) {
            let (lens, depth) = (view.camera.lens, view.depth)
            clip = try view.clipFromScene
            let rows = clip.transpose
            sizes = SIMD4(simd_length(simd_make_float3(rows[0])), simd_length(simd_make_float3(rows[1])), 0, simd_length(simd_make_float3(rows[3])))
            extent = SIMD2(Float(lens.width), Float(lens.height))
            (wide, aside) = (1 + 2 * margin / extent, 2 * reach / lens.size)
            near = depth.reciprocal == 0 ? 1 : 1 / max(depth.offset, depth.offset + depth.scale)
            eye = simd_length(simd_make_float3(view.camera.view_to_world.rows.3))
            self.spacing = spacing
        }

        func bounds(of place: SIMD3<Float>, within reach: Float) -> Bounds {
            let (seen, error) = (clip * SIMD4(place, 1), sizes * (reach + eye) * Self.rounding)
            let depth = seen.w - error.w
            let share: SIMD2<Float> = depth > 0 ? seen.lowHalf / seen.w : .zero
            let slack: SIMD2<Float> = depth > 0 ? (error.lowHalf + simd_abs(share) * error.w) / depth : SIMD2(repeating: .infinity)
            let side: SIMD2<Float> = (seen.w + error.w) * wide + aside + error.lowHalf
            return Bounds(low: share - slack, high: share + slack, inside: SIMD4(lowHalf: side - seen.lowHalf, highHalf: side + seen.lowHalf), depth: depth)
        }

        func samples(_ bounds: Bounds) -> Int {
            let limit: SIMD2<Float> = wide + aside / max(bounds.depth, near)
            let span: SIMD2<Float> = simd_max(simd_min(bounds.high, limit) - simd_max(bounds.low, -limit), .zero) * extent / 2
            let count = (simd_length(span) * (1 + Self.rounding) / spacing).rounded(.up)
            let most = Float(viewport_most_samples)
            return bounds.inside.min() < 0 ? 1 : Int(count < most ? max(count, 1) : most)
        }
    }

    private func chains(of bodies: [viewport_body], in window: Window, at levels: [viewport_level], splitting pieces: Int) throws(RenderingError) -> [(segments: Int, samples: Int)] {
        try zip(bodies, zip(meshes, topologies)).map { body, model throws(RenderingError) -> [(segments: Int, samples: Int)] in
            let (mesh, topology) = model
            let axes = simd_float3x3(SIMD3<Float>(body.x), SIMD3<Float>(body.y), SIMD3<Float>(body.z))
            let (start, size) = (SIMD3<Float>(body.origin), simd_length(SIMD3(simd_length(axes[0]), simd_length(axes[1]), simd_length(axes[2]))))
            let points: UnsafeBufferPointer<packed_float3> = try unsafe mesh.rows(at: body.positions, count: mesh.vertices)
            let places = unsafe points.map { point -> (scene: SIMD3<Float>, reach: Float) in (axes * SIMD3<Float>(point) + start, size * simd_length(SIMD3<Float>(point)) + simd_length(start)) }
            let bounds = places.map { place in window.bounds(of: place.scene, within: place.reach) }
            let edges: UnsafeBufferPointer<viewport_edge> = unsafe topology.rows(in: 0, count: Int(topology.record.drawn_edges))
            let lines = unsafe edges.map { edge -> (ends: (UInt32, UInt32), samples: Int) in (edge.ends, window.samples(bounds[Int(edge.ends.0)].union(bounds[Int(edge.ends.1)])) + pieces - 1) }
            let corners: UnsafeBufferPointer<UInt32> = try unsafe mesh.rows(at: body.triangles, count: 3 * mesh.triangles)
            let (none, reach) = ([Float](repeating: 0, count: mesh.vertices), places.map(\.reach).max() ?? 0)
            let crossed = levels.reduce((segments: 0, samples: 0)) { held, level in
                let (origin, normal) = (SIMD3<Float>(level.plane.origin), simd_cross(SIMD3<Float>(level.plane.across), SIMD3<Float>(level.plane.up)))
                let (values, slack): ([Float], Float) =
                    switch level.field {
                    case .distance: (places.map { place in simd_dot(normal, place.scene - origin) }, (reach + simd_length(origin)) * Window.rounding)
                    case .attribute: (topology.record.attributes == 0 ? none : unsafe Array(topology.rows(in: topology.buffers.count - 1, count: mesh.vertices)), 0)
                    case .facing, .light: (none, 1)
                    }
                return (0..<mesh.triangles).reduce(held) { held, face in
                    let (a, b, c) = unsafe (Int(corners[3 * face]), Int(corners[3 * face + 1]), Int(corners[3 * face + 2]))
                    let count = level.crossings(from: min(values[a], values[b], values[c]) - slack, to: max(values[a], values[b], values[c]) + slack)
                    return count == 0 ? held : (held.segments + count, held.samples + count * window.samples(bounds[a].union(bounds[b]).union(bounds[c])))
                }
            }
            let runs = mesh.triangles > 0 ? [lines[...]] : lines.chunked { one, other in one.ends.1 == other.ends.0 }
            return runs.map { run in (pieces * run.count + crossed.segments, run.reduce(crossed.samples) { sum, line in sum + line.samples }) }
        }.flatMap(\.self)
    }
}

// --- [DRAWING]

extension ViewportLines {
    public func drafted(
        by rules: [Rule] = [Rule()], at levels: [viewport_level] = [], cut section: ViewportSection = ViewportSection(), behind surface: ViewportSurfaces? = nil, from camera: ViewportCamera,
        as lines: viewport_lines = .drafted, on page: vector_page = vector_page(), into picture: any MTLTexture, load: MTLLoadAction = .load
    ) -> Pass {
        .recorded("Viewport.Lines", filling: picture) { graph throws(RenderingError) in
            try RenderingError.require(meshes.map(\.columns) == topologies.map(\.source), .parameters)
            let bodies = try meshes.map { mesh throws(RenderingError) in try mesh.placed(from: camera.origin) }
            let (view, extent) = (try camera.views(over: picture.extent), SIMD2<Float>(picture.extent))
            let lens = view.whole.camera.lens
            let pens = rules.flatMap(\.pens).map { pen in pen?.scaled(across: camera.pixel, of: SIMD2(Float(lens.width), Float(lens.height))) }
            func reach(_ isDrawing: Bool) -> Float { pens.compactMap(\.self).filter { pen in pen.isDrawing == isDrawing }.map { pen in pen.reach(in: extent) }.reduce(0, max) }
            let (margin, wide, spacing) = (reach(false) + 2, reach(true), viewport_lines.held(lines.spacing / camera.pixel, at: \.spacing))

            // --- [ROOM]

            let kinds = rules.reduce(into: viewport_line_flags()) { held, rule in held.formUnion(rule.kinds) }
            let own = section.planes.indices.map { index in UInt32(index + 1) }.filter { cut in kinds.contains(.cut) && !levels.contains { level in level.cut == cut } }
            let crossings = levels + own.map { cut in viewport_level(.distance, as: .cut, cut: cut) }
            let placedLevels = try crossings.map { level throws(RenderingError) -> viewport_level in
                let plane = level.cut == 0 ? nil : try RenderingError.require(section.planes.dropFirst(Int(level.cut) - 1).first, or: .unmet(.region)).record(from: camera.origin)
                return level.with { row in (row.plane, row.first) = (plane ?? level.plane, plane == nil ? level.first : level.first - max(section.tolerance, 0)) }
            }
            let window = try Window(of: view.local, margin: margin, reach: wide, spacing: spacing)
            let chains = try chains(of: bodies, in: window, at: placedLevels, splitting: kinds.contains(.contour) ? 3 : 1)
            let (segments, samples) = (max(1, chains.map(\.segments).reduce(0, +)), max(1, chains.map(\.samples).reduce(0, +)))
            let isFading = pens.contains { pen in (pen?.sketch?.fading ?? 0) > 0 }
            let stations = min(Int(lines.stations == 0 && isFading ? 8 : lines.stations), Int(viewport_most_samples))
            let pieces = chains.map { chain in chain.segments + (stations > 0 ? chain.samples / stations : 0) }
            let total = max(1, pieces.reduce(0, +))
            let runs = surface == nil && section.planes.isEmpty ? segments : samples
            let counts = zip(meshes, topologies).map { mesh, topology in SIMD3(Int(topology.record.drawn_edges), mesh.triangles, mesh.vertices) }
            let starts = counts.reductions(.zero) { sum, count in sum &+ count }
            let whole = starts[counts.count]
            func require(_ count: Int, within limit: Int) throws(RenderingError) { try RenderingError.require(count <= limit, .capacity(count, limit: limit)) }
            try require(segments, within: Int(viewport_most_segments))
            try require(samples, within: Int(UInt32.max / 2))
            try require(max(whole.x + whole.y, whole.z * rules.count), within: Int(UInt32.max) - 1)

            // --- [ROWS]

            let none = UInt32(viewport_none)
            let palettes = pens.map { pen in pen.map { pen in [pen.color] + pen.materials } ?? [] }
            let firsts = palettes.map(\.count).reductions(0, +)
            let rows = rules.enumerated().map { index, rule -> viewport_pen in
                let first = rule.pens.count * index
                let halo = first + rule.pens.count - 1
                func stroke(_ row: Int) -> viewport_pen_stroke {
                    let materials = max(palettes[row].count - 1, 0)
                    return viewport_pen_stroke(
                        stroke: pens[row] == nil ? none : UInt32(row), beneath: rule.halo == nil ? none : UInt32(halo), beneath_paint: (rule.halo?.color.w ?? 0) > 0 ? UInt32(firsts[halo]) : none,
                        paint: UInt32(firsts[row] + min(materials, 1)), paints: UInt32(materials))
                }
                return viewport_pen(kinds: rule.kinds, visible: stroke(first), hidden: stroke(first + 1), within: stroke(first + 2))
            }
            let placed = zip(topologies, starts).map { topology, start in
                topology.record.with { row in (row.first_edge, row.first_triangle, row.first_vertex) = (UInt32(start.x), UInt32(start.y), UInt32(start.z)) }
            }
            let cut = try section.record(seen: view.local, from: camera.origin)
            let settings = lines.with { row in
                (row.section, row.bodies, row.pens, row.levels) = (cut, UInt32(meshes.count), UInt32(rows.count), UInt32(crossings.count))
                (row.edges, row.triangles, row.vertices) = (UInt32(whole.x), UInt32(whole.y), UInt32(whole.z))
                (row.segments, row.samples, row.joints, row.ribbons) = (UInt32(segments), UInt32(samples), UInt32(total + segments), UInt32(runs))
                (row.spacing, row.margin, row.reach, row.stations) = (spacing, margin, wide, UInt32(stations))
            }.held

            // --- [CURVES]

            let columns = topologies.flatMap(\.buffers).map { buffer in PassResourceUsage(resource: buffer, access: .read(stages: .dispatch)) }
            let reached = try columns + meshes.map { mesh throws(RenderingError) in try mesh.reads(in: .dispatch) }.flatMap(\.self)
            let model: [viewport_drawing_role: Pass.Plan.Resource?] = [.bodies: .array(bodies, accesses: reached), .topologies: .array(placed, accesses: reached)]
            let joints = try graph.buffer(of: vector_joint.self, count: total + segments, label: "Viewport.LineJoints")
            let distances = try graph.buffer(of: Float.self, count: total + segments, label: "Viewport.LineDistances")
            let paths = try graph.buffer(of: vector_ribbon_path.self, count: segments, label: "Viewport.LinePaths")
            let ribbons = try graph.buffer(of: vector_ribbon.self, count: runs, label: "Viewport.LineRibbons")
            let started: [8 of UInt32] = [0, 0, 0, 0, 0, 0, 1, 1]
            let totals = try graph.scratch.allocate(started.span)
            let written: [viewport_drawing_role: Pass.Plan.Resource] = [
                .joints: .buffer(joints), .distances: .buffer(distances), .paths: .buffer(paths), .ribbons: .buffer(ribbons),
                .counts: .buffer(totals.buffer, offset: totals.offset, length: MemoryLayout<viewport_line_counts>.stride)
            ]
            try graph.encode(
                unsafe Pass.Plan(
                    viewport_drawing_plan, size: picture.extent, reading: Pass.Plan.Role.numbered(model).merging(surface?.reading() ?? [:]) { model, _ in model },
                    writing: Pass.Plan.Role.numbered(written), library: EffectLibrary.planLibrary
                ) { arena in unsafe viewport_drawing(lines: settings, pens: arena.copy(rows), levels: arena.buffer(crossings)) })

            // --- [INK]

            let paints = palettes.flatMap(\.self)
            let drawn = VectorRibbons(
                strokes: pens.map { pen in VectorRibbons.Stroke(width: pen?.width ?? 0, style: pen?.style ?? .standard, sketch: pen?.sketch, medium: pen?.medium) }, paints: paints,
                joined: VectorRibbons.Joined(paths: .buffer(paths), joints: .buffer(joints), distances: .buffer(distances)),
                view: vector_ribbon_view(transform: packed_float4x4(rows: window.clip.columns), extent: extent, scale: extent.y / view.local.camera.lens.size.y, nearest: 0x1p-20, moving: 1),
                page: page, gathers: pens.contains { pen in pen?.medium != nil } || paints.contains { paint in paint.w < 1 }, hasHalos: rules.contains { rule in rule.halo != nil })
            let first = try RenderingError.require(MemoryLayout<viewport_line_counts>.offset(of: \.drawn), or: .unmet(.parameters))
            let slice = VectorRibbons.Slice(
                ribbons: .buffer(ribbons, length: runs * MemoryLayout<vector_ribbon>.stride), grid: .indirect(arguments: totals.buffer, offset: totals.offset + first),
                pieces: (longest: (pieces.max() ?? 0) + 1, total: total + runs))
            try graph.encode(drawn.pass([slice], into: picture, load: load, label: "Viewport.Ink", graph: &graph))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension viewport_lines { public static let drafted = Self().with { lines in (lines.crease, lines.bias, lines.spacing, lines.steadied) = (.pi / 6, 0.002, 1, 2) } }

extension viewport_level {
    public init(
        _ field: viewport_field, as kind: viewport_line_flags, on plane: viewport_plane = viewport_plane(), toward light: SIMD4<Float> = .zero, first: Float = 0, every interval: Float = .infinity,
        count: UInt32 = 1, cut: UInt32 = 0, material: UInt32 = viewport_every_surface
    ) { self.init(plane: plane, light: light, field: field, kind: kind, first: first, interval: interval, count: count, cut: cut, material: material) }

    fileprivate func crossings(from least: Float, to most: Float) -> Int {
        func step(_ value: Float) -> Float { value < first ? -1 : min(((value - first) / interval).rounded(.down), Float(count) - 1) }
        return max(0, Int(exactly: step(most) - step(least)) ?? 0)
    }
}
