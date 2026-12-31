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

        fileprivate func reach(in extent: SIMD2<Float>) throws(RenderingError) -> Float {
            try VectorStroke(width: width, style: style).margin(in: extent) + (sketch.map { sketch in max(sketch.overshoot, 0) + 4 * abs(sketch.wobble) } ?? 0)
        }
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
        let edges: any MTLBuffer
        let attributes: (any MTLBuffer)?
        let reads: [PassResourceUsage]

        init(_ record: viewport_topology, edges: any MTLBuffer, written: Int, sides: (any MTLBuffer)? = nil, marks: (any MTLBuffer)? = nil, attributes: (any MTLBuffer)? = nil) throws(RenderingError) {
            self.record = record
            self.edges = edges
            self.attributes = attributes
            let access = ResourceAccess.read(stages: .dispatch)
            let rows = try PassResourceUsage(buffer: edges, offset: 0, length: written * MemoryLayout<viewport_edge>.stride, access: access)
            let flags = try marks.map { marks throws(RenderingError) in try PassResourceUsage(buffer: marks, offset: 0, length: written * MemoryLayout<UInt32>.stride, access: access) }
            reads = [rows, flags].compactMap(\.self) + [sides, attributes].compactMap(\.self).map { buffer in PassResourceUsage(resource: buffer, access: access) }
        }
    }

    public private(set) var meshes: [ViewportMesh]

    private let topologies: [Topology]

    public init(_ drawings: [Self]) { (meshes, topologies) = (drawings.flatMap(\.meshes), drawings.flatMap(\.topologies)) }

    public init(_ lines: [[SIMD3<Float>]], from origin: SIMD3<Double> = .zero, on device: any MTLDevice) throws(RenderingError) {
        let (none, points) = (UInt32(viewport_none), lines.joined())
        let count = points.count
        try RenderingError.require(count < Int(viewport_turning), .capacity(count, limit: Int(viewport_turning) - 1))
        let edges = count - lines.count { line in !line.isEmpty }
        try RenderingError.require(origin.isFinite && edges > 0 && points.allSatisfy(\.isFinite), .parameters)
        let places = try device.buffer(packing: points.lazy.map { point in packed_float3(point) }, label: "Viewport.LinePoints")
        let starts = lines.lazy.reductions(0) { offset, line in offset + line.count }
        let connections = try device.buffer(writing: edges, as: viewport_edge.self, label: "Viewport.LineEdges") { output in
            zip(lines, starts).forEach { line, start in
                line.indices.dropFirst().forEach { index in
                    let end = UInt32(start + index)
                    let edge = viewport_edge(ends: (end - 1, end), faces: (none, none))
                    output.append(edge)
                }
            }
        }
        let mesh = try unsafe ViewportMesh(viewport_body(positions: places.gpuAddress), vertices: count, triangles: 0, materials: 0, largestSlot: 0, largestPart: 0, origin: origin, buffers: [places])
        let record = viewport_topology().with { row in (row.edges, row.drawn_edges) = (connections.gpuAddress, UInt32(edges)) }
        (meshes, topologies) = ([mesh], [try Topology(record, edges: connections, written: edges)])
    }

    public init(of mesh: ViewportMesh, marking lines: [SIMD2<UInt32>] = [], attributes: [Float] = [], on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require(mesh.buffers.first?.device === device, .sameDevice)
        let (body, corners) = (mesh.columns, 3 * mesh.triangles)
        let room = corners + lines.count
        let isValued = [0, mesh.vertices].contains(attributes.count) && attributes.allSatisfy(\.isFinite)
        try RenderingError.require(room > 0 && isValued && lines.allSatisfy { pair in pair.max() < mesh.vertices }, .parameters)
        try RenderingError.require(room < Int(UInt32.max), .capacity(room, limit: Int(UInt32.max) - 1))
        let edges = try device.buffer(of: viewport_edge.self, count: room, options: .storageModeShared, label: "Viewport.LineEdges")
        let sides = try device.buffer(of: UInt32.self, count: max(corners, 1), options: .storageModeShared, label: "Viewport.LineSides")
        let marks: (any MTLBuffer)? = try lines.isEmpty ? nil : device.buffer(of: UInt32.self, count: room, options: .storageModeShared, label: "Viewport.LineMarks")
        let values: (any MTLBuffer)? = try attributes.isEmpty ? nil : device.buffer(copying: attributes.span, label: "Viewport.LineAttributes")
        defer { extendLifetime(mesh) }
        let counts = try lines.withUnsafeBufferPointer { pairs throws(RenderingError) in
            try unsafe pairs.withMemoryRebound(to: UInt32.self) { ends throws(RenderingError) in
                var source = try unsafe viewport_mesh(
                    positions: mesh.rows(at: body.positions, count: mesh.vertices).baseAddress, triangles: mesh.rows(at: body.triangles, count: corners).baseAddress, lines: ends.baseAddress,
                    normals: mesh.rows(at: body.normals, count: body.by_vertex.contains(.normals) ? mesh.vertices : corners).baseAddress,
                    slots: mesh.rows(at: body.slots, count: mesh.triangles).baseAddress, parts: mesh.rows(at: body.parts, count: mesh.triangles).baseAddress, vertex_count: UInt32(mesh.vertices),
                    triangle_count: UInt32(mesh.triangles), line_count: UInt32(lines.count), by_vertex: body.by_vertex)
                return unsafe viewport_edges_write(
                    &source, edges.contents().bindMemory(to: viewport_edge.self, capacity: room), sides.contents().bindMemory(to: UInt32.self, capacity: max(corners, 1)),
                    marks?.contents().bindMemory(to: UInt32.self, capacity: room))
            }
        }
        try RenderingError.require(counts.written > 0 && counts.drawn <= counts.written && counts.written <= room, .parameters)
        let record = viewport_topology().with { row in
            (row.edges, row.sides, row.marks, row.attributes) = (edges.gpuAddress, sides.gpuAddress, marks?.gpuAddress ?? 0, values?.gpuAddress ?? 0)
            row.drawn_edges = counts.drawn
        }
        (meshes, topologies) = ([mesh], [try Topology(record, edges: edges, written: Int(counts.written), sides: sides, marks: marks, attributes: values)])
    }

    public init(meshes rows: [(mesh: ViewportMesh, lines: [SIMD2<UInt32>], attributes: [Float])]) throws(RenderingError) {
        let device = try RenderingError.require(rows.first?.mesh.buffers.first?.device, or: .unmet(.requiredInput))
        try self.init(rows.map { row throws(RenderingError) in try Self(of: row.mesh, marking: row.lines, attributes: row.attributes, on: device) })
    }

    public mutating func place(_ mesh: ViewportMesh, at index: Int) throws(RenderingError) {
        try RenderingError.require(meshes.indices.contains(index), .region)
        try RenderingError.require(mesh.triangles > 0 && meshes[index].sharesGeometry(with: mesh), .parameters)
        meshes[index] = mesh
    }
}

// --- [SAMPLES]

extension ViewportLines {
    struct Window {
        static let rounding = 32 * Float.ulpOfOne

        let clip: simd_float4x4
        private let sizes: SIMD4<Float>
        private let extent: SIMD2<Float>
        private let wide: SIMD2<Float>
        private let aside: SIMD2<Float>
        private let eye: SIMD3<Float>
        private let forward: SIMD3<Float>
        private let near: Float
        private let spacing: Float

        init(of view: shading_camera_view, margin: Float, reach: Float, spacing: Float) throws(RenderingError) {
            let (lens, depth) = (view.camera.lens, view.depth)
            clip = try view.clipFromScene
            let rows = clip.transpose
            extent = SIMD2(Float(lens.width), Float(lens.height))
            let axes = view.camera.view_to_world.rows
            let step = lens.size / extent
            let screen = SIMD2(simd_length(simd_make_float3(axes.0) * step.x), simd_length(simd_make_float3(axes.1) * step.y))
            (wide, aside) = (1 + 2 * margin / extent, 2 * reach / (extent * screen))
            try RenderingError.require(wide.isFinite && aside.isFinite && screen.isFinite && spacing.isFinite && spacing > 0, .parameters)
            near = depth.reciprocal == 0 ? min(depth.offset, depth.offset + depth.scale) : 1 / max(depth.offset, depth.offset + depth.scale)
            eye = simd_make_float3(axes.3)
            forward = -simd_make_float3(axes.2)
            sizes = SIMD4(simd_length(simd_make_float3(rows[0])), simd_length(simd_make_float3(rows[1])), simd_length(simd_make_float3(rows[3])), simd_length(forward))
            self.spacing = spacing
        }

        func projected(_ point: SIMD3<Float>) -> SIMD4<Float> {
            let at = clip * SIMD4(point, 1)
            return SIMD4(at.x, at.y, at.w, simd_dot(point - eye, forward) - near)
        }

        func samples(_ first: SIMD4<Float>, _ second: SIMD4<Float>, _ third: SIMD4<Float>? = nil, reach: Float) -> Int {
            let magnitude = simd_max(simd_abs(first), simd_max(simd_abs(second), simd_abs(third ?? first)))
            let error = (sizes * (reach + simd_length(eye)) + magnitude + SIMD4(1, 1, 0, abs(near))) * Self.rounding
            let saturated = Int(viewport_most_samples)
            func inside(_ point: SIMD4<Float>) -> SIMD4<Float> {
                let side = (point.z + error.z) * wide + aside
                let radius = side + error.lowHalf + (simd_abs(point.z * wide) + aside) * Self.rounding
                return SIMD4(lowHalf: radius - point.lowHalf, highHalf: radius + point.lowHalf)
            }
            func entry(_ start: Float, _ end: Float, _ head: SIMD4<Float>, _ tail: SIMD4<Float>) -> Float {
                let ahead = start + error.w
                let nearShare = ahead < 0 ? -ahead / (end - start) : 0
                let sides = SIMD4<Float>.zero.replacing(with: -head / (tail - head), where: head .< 0)
                return max(0, max(nearShare, sides.max()) - Self.rounding)
            }
            func projected(_ point: SIMD4<Float>) -> SIMD4<Float> {
                let depth = point.z - error.z
                let share: SIMD2<Float> = point.lowHalf / point.z
                let slack = (error.lowHalf + simd_abs(share) * error.z) / depth
                return depth > 0 ? SIMD4(lowHalf: slack - share, highHalf: slack + share) : SIMD4(repeating: .infinity)
            }
            func edge(_ start: SIMD4<Float>, _ end: SIMD4<Float>) -> SIMD4<Float> {
                let (head, tail) = third == nil ? (inside(start), inside(end)) : (SIMD4<Float>.zero, SIMD4<Float>.zero)
                let (from, to) = (entry(start.w, end.w, head, tail), entry(end.w, start.w, tail, head))
                let outside = max(start.w, end.w) + error.w < 0 || from + to > 1 || simd_max(head, tail).min() < 0
                return outside ? SIMD4(repeating: -.infinity) : simd_max(projected(simd_mix(start, end, SIMD4(repeating: from))), projected(simd_mix(end, start, SIMD4(repeating: to))))
            }
            let pair = edge(first, second)
            let box = third.map { last in simd_max(pair, simd_max(edge(first, last), edge(second, last))) } ?? pair
            let depth = min(first.z, second.z, third?.z ?? first.z) - error.z
            let visibleDepth = depth > 0 ? depth : near - error.w - error.z
            let limit = wide + aside / visibleDepth
            let length = simd_min(box.lowHalf, limit) + simd_min(box.highHalf, limit)
            let span = simd_max(length + Self.rounding * limit, .zero) * extent / 2
            let count = (simd_length(span) * (1 + Self.rounding) / spacing).rounded(.up)
            return switch (first.isFinite && second.isFinite && third?.isFinite != false && error.isFinite, box.isFinite) {
            case (true, _) where box.max() == -.infinity: 1
            case (true, true) where visibleDepth > 0 && length.min() < -Self.rounding * limit.max(): 1
            case (true, true) where visibleDepth > 0 && count < Float(saturated): max(1, Int(count))
            default: saturated
            }
        }
    }

    private struct Capacity {
        let segments: Int
        let samples: Int
        let pieces: Int
        let longest: Int

        static let empty = Self(segments: 0, samples: 0, pieces: 0, longest: 0)

        func adding(_ other: Self, joining: Bool = false) -> Self {
            let sum = min(pieces + other.pieces, Int(UInt32.max))
            return Self(
                segments: min(segments + other.segments, Int(UInt32.max)), samples: min(samples + other.samples, Int(UInt32.max)), pieces: sum, longest: joining ? sum : max(longest, other.longest))
        }
    }

    private func capacity(of body: viewport_body, at index: Int, in window: Window, levels: [viewport_level], splitting: Bool, stations: Int, tolerance: Float) throws(RenderingError) -> Capacity {
        let (mesh, topology) = (meshes[index], topologies[index])
        defer { extendLifetime(mesh) }
        let axes = simd_float3x3(SIMD3<Float>(body.x), SIMD3<Float>(body.y), SIMD3<Float>(body.z))
        let (start, size) = (SIMD3<Float>(body.origin), simd_length(SIMD3(simd_length(axes[0]), simd_length(axes[1]), simd_length(axes[2]))))
        let points: UnsafeBufferPointer<packed_float3> = try unsafe mesh.rows(at: body.positions, count: mesh.vertices)
        func place(_ index: Int) -> (scene: SIMD3<Float>, reach: Float) {
            let point = unsafe SIMD3<Float>(points[index])
            return (axes * point + start, size * simd_length(point) + simd_length(start))
        }
        let reach = (0..<mesh.vertices).reduce(Float.zero) { reach, index in
            let point = place(index)
            return point.scene.isFinite && point.reach.isFinite ? max(reach, point.reach) : .infinity
        }
        try RenderingError.require(reach.isFinite, .parameters)
        func room(_ count: Int, _ a: Int, _ b: Int, _ c: Int? = nil) -> Capacity {
            let (first, second, third) = (place(a), place(b), c.map(place))
            let reach = max(first.reach, second.reach, third?.reach ?? 0)
            let samples = window.samples(window.projected(first.scene), window.projected(second.scene), third.map { window.projected($0.scene) }, reach: reach)
            let joints = count * (stations == 0 ? 1 : (samples + stations - 1) / stations)
            return Capacity(segments: count, samples: count * samples, pieces: joints, longest: joints)
        }
        let lines = try unsafe topology.edges.withRows(of: viewport_edge.self, count: Int(topology.record.drawn_edges)) { edges in
            let runs = edges.indices.reduce((complete: Capacity.empty, current: Capacity.empty)) { runs, index in
                let edge = edges[index]
                let count = splitting && edge.faces.0 != UInt32(viewport_none) && edge.faces.1 != UInt32(viewport_none) ? 3 : 1
                let next = room(count, Int(edge.ends.0), Int(edge.ends.1))
                let joined = mesh.triangles > 0 || index == 0 || edges[index - 1].ends.1 == edge.ends.0
                return joined ? (complete: runs.complete, current: runs.current.adding(next, joining: true)) : (complete: runs.complete.adding(runs.current), current: next)
            }
            return runs.complete.adding(runs.current)
        }
        let corners: UnsafeBufferPointer<UInt32> = try unsafe mesh.rows(at: body.triangles, count: 3 * mesh.triangles)
        return try levels.map { level throws(RenderingError) -> Capacity in
            func crossing(slack: Float, _ value: (Int) -> Float) -> Capacity {
                (0..<mesh.triangles).reduce(Capacity.empty) { held, face in
                    let (a, b, c) = unsafe (Int(corners[3 * face]), Int(corners[3 * face + 1]), Int(corners[3 * face + 2]))
                    let (x, y, z) = (value(a), value(b), value(c))
                    let count = level.crossings(from: min(x, y, z) - slack, to: max(x, y, z) + slack)
                    return count == 0 ? held : held.adding(room(count, a, b, c), joining: true)
                }
            }
            let origin = SIMD3<Float>(level.plane.origin)
            let normal = simd_cross(SIMD3<Float>(level.plane.across), SIMD3<Float>(level.plane.up))
            return switch level.field {
            case .distance:
                crossing(slack: (reach + simd_length(origin)) * simd_length(normal) * Window.rounding) { index in simd_dot(normal, place(index).scene - origin) + (level.cut == 0 ? 0 : tolerance) }
            case .attribute: try unsafe topology.attributes?.withRows(of: Float.self, count: mesh.vertices) { values in crossing(slack: 0) { index in values[index] } } ?? .empty
            case .facing, .light: crossing(slack: 1 + Window.rounding) { _ in 0 }
            }
        }.reduce(lines) { total, level in total.adding(level, joining: true) }
    }
}

// --- [DRAWING]

extension ViewportLines {
    public func drafted(
        shown: [UInt32]? = nil, by rules: [Rule] = [Rule()], at levels: [viewport_level] = [], levelOrigin: SIMD3<Double>? = nil, cut section: ViewportSection = ViewportSection(),
        behind surface: ViewportSurfaces? = nil, from camera: ViewportCamera, as lines: viewport_lines = .drafted, fadingStations: UInt32 = 8, on page: vector_page = vector_page(),
        into picture: any MTLTexture, load: MTLLoadAction = .load
    ) -> Pass {
        .recorded("Viewport.Lines", filling: picture) { graph throws(RenderingError) in
            let order = try ViewportMesh.selection(shown, in: meshes, on: picture.device)
            try RenderingError.require(none: viewport_lines.refusals(of: Double(rules.count), at: \.pens))
            try surface?.points.requireGrid(over: picture)
            try surface?.identities?.requireFormat(.rg32Uint)
            let (view, extent) = (try camera.views(over: picture.extent), SIMD2<Float>(picture.extent))
            let lens = view.whole.camera.lens
            let pens = rules.flatMap(\.pens).map { pen in pen?.scaled(across: camera.pixel, of: SIMD2(Float(lens.width), Float(lens.height))) }
            func reach(_ isDrawing: Bool) throws(RenderingError) -> Float {
                try pens.compactMap(\.self).filter { pen in pen.isDrawing == isDrawing }.map { pen throws(RenderingError) in try pen.reach(in: extent) }.max() ?? 0
            }
            let (margin, wide, spacing) = (try reach(false) + 2, try reach(true), viewport_lines.held(lines.spacing / camera.pixel, at: \.spacing))
            let cut = try section.record(seen: view.local, from: camera.origin)
            let kinds = rules.reduce(viewport_line_flags()) { held, rule in held.union(rule.kinds) }
            let own = section.planes.indices.map { index in UInt32(index + 1) }.filter { cut in kinds.contains(.cut) && !levels.contains { level in level.cut == cut } }
            let requested = levels + own.map { cut in viewport_level(.distance, as: .cut, cut: cut) }
            try RenderingError.require(none: viewport_lines.refusals(of: Double(requested.count), at: \.levels))
            let shift = levelOrigin.map { origin in origin - camera.origin } ?? .zero
            let crossings = try requested.map { level throws(RenderingError) in try level.placed(in: section, from: camera.origin, shifting: shift) }
            let active = crossings.filter { level in level.count > 0 && kinds.contains(level.kind) }
            let window = try Window(of: view.local, margin: margin, reach: wide, spacing: spacing)
            let isFading = pens.contains { pen in (pen?.sketch?.fading ?? 0) > 0 }
            let stations = min(Int(lines.stations == 0 && isFading ? fadingStations : lines.stations), Int(viewport_most_samples))
            let selected = try order.uniqued().map { index throws(RenderingError) in
                let mesh = meshes[index]
                let body = try mesh.placed(from: camera.origin)
                let space = try capacity(of: body, at: index, in: window, levels: active, splitting: kinds.contains(.contour), stations: stations, tolerance: cut.tolerance)
                let count = SIMD3(Int(topologies[index].record.drawn_edges), mesh.triangles, mesh.vertices)
                let reads = try mesh.reads(in: .dispatch)
                return (index: index, body: body, space: space, count: count, reads: reads)
            }
            let lookup = Dictionary(uniqueKeysWithValues: selected.map { row in (row.index, row) })
            let rowsInOrder = order.compactMap { index in lookup[index] }
            let room = rowsInOrder.reduce(Capacity.empty) { room, row in room.adding(row.space) }
            let (segments, samples, total) = (max(1, room.segments), max(1, room.samples), max(1, room.pieces))
            let depth = view.local.depth
            let signed = depth.reciprocal == 0 && -lines.held.bias * min(depth.offset, depth.offset + depth.scale) >= 0x1p20
            let runs = surface == nil && section.planes.isEmpty && !signed ? segments : samples
            let limit = Int(UInt32.max) - 1
            let starts = rowsInOrder.map(\.count).reductions(SIMD3<Int>.zero) { sum, count in SIMD3(min(limit + 1, sum.x + count.x), min(limit + 1, sum.y + count.y), min(limit + 1, sum.z + count.z)) }
            let whole = starts[order.count]
            try RenderingError.require(segments <= Int(viewport_most_segments), .capacity(segments, limit: Int(viewport_most_segments)))
            try RenderingError.require(samples <= limit / 2, .capacity(samples, limit: limit / 2))
            try RenderingError.require(whole.x + whole.y <= limit && whole.z <= limit / rules.count, .parameters)

            let none = UInt32(viewport_none)
            let palettes = pens.map { pen in pen.map { pen in [pen.color] + pen.materials } ?? [] }
            let firsts = palettes.map(\.count).reductions(0, +)
            try RenderingError.require(firsts[palettes.count] <= limit, .capacity(firsts[palettes.count], limit: limit))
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
            let placed = zip(order, starts).map { index, start in
                topologies[index].record.with { row in (row.first_edge, row.first_triangle, row.first_vertex) = (UInt32(start.x), UInt32(start.y), UInt32(start.z)) }
            }
            let settings = lines.with { row in
                (row.section, row.bodies, row.pens, row.levels) = (cut, UInt32(order.count), UInt32(rows.count), UInt32(crossings.count))
                (row.edges, row.triangles, row.vertices) = (UInt32(whole.x), UInt32(whole.y), UInt32(whole.z))
                (row.segments, row.samples, row.joints, row.ribbons) = (UInt32(segments), UInt32(samples), UInt32(total + segments), UInt32(runs))
                (row.spacing, row.margin, row.reach, row.stations) = (spacing, margin, wide, UInt32(stations))
            }.held

            let columns = selected.flatMap { row in topologies[row.index].reads }
            let model: [viewport_drawing_role: Pass.Plan.Resource?] = [.bodies: .array(rowsInOrder.map(\.body), accesses: selected.flatMap(\.reads)), .topologies: .array(placed, accesses: columns)]
            func column<Row: BitwiseCopyable>(_ type: Row.Type, count: UInt32, label: String) throws(RenderingError) -> (write: Pass.Plan.Resource, read: Pass.Argument) {
                let buffer = try graph.buffer(of: type, count: Int(count), label: label)
                let length = Int(count) * MemoryLayout<Row>.stride
                return (.buffer(buffer, length: length), .buffer(buffer, length: length))
            }
            let joints = try column(vector_joint.self, count: settings.joints, label: "Viewport.LineJoints")
            let distances = try column(Float.self, count: settings.joints, label: "Viewport.LineDistances")
            let paths = try column(vector_ribbon_path.self, count: settings.segments, label: "Viewport.LinePaths")
            let ribbons = try column(vector_ribbon.self, count: settings.ribbons, label: "Viewport.LineRibbons")
            let totals = try graph.scratch.allocate(viewport_line_counts())
            let written: [viewport_drawing_role: Pass.Plan.Resource] = [
                .joints: joints.write, .distances: distances.write, .paths: paths.write, .ribbons: ribbons.write, .counts: .buffer(totals.buffer, offset: totals.offset, length: totals.byteCount)
            ]
            let inputs = Pass.Plan.Role.numbered(model).merging(surface?.reading() ?? [:]) { model, _ in model }
            try graph.encode(
                unsafe Pass.Plan(viewport_drawing_plan, size: picture.extent, reading: inputs, writing: Pass.Plan.Role.numbered(written), library: EffectLibrary.planLibrary) { arena in
                    unsafe viewport_drawing(lines: settings, pens: arena.copy(rows), levels: arena.buffer(crossings))
                })

            let paints = palettes.flatMap(\.self)
            let drawn = VectorRibbons(
                strokes: pens.map { pen in VectorRibbons.Stroke(width: pen?.width ?? 0, style: pen?.style ?? .standard, sketch: pen?.sketch, medium: pen?.medium) }, paints: paints,
                joined: VectorRibbons.Joined(paths: paths.read, joints: joints.read, distances: distances.read),
                view: vector_ribbon_view(transform: packed_float4x4(rows: window.clip.columns), extent: extent, scale: extent.y / view.local.camera.lens.size.y, nearest: 0x1p-20, moving: 1),
                page: page, gathers: pens.contains { pen in pen?.medium != nil } || paints.contains { paint in paint.w < 1 }, hasHalos: rules.contains { rule in rule.halo != nil })
            let first = try RenderingError.require(MemoryLayout<viewport_line_counts>.offset(of: \.drawn), or: .unmet(.parameters))
            let slice = VectorRibbons.Slice(ribbons: ribbons.read, grid: .indirect(arguments: totals.buffer, offset: totals.offset + first), pieces: (longest: room.longest + 1, total: total + runs))
            try graph.encode(drawn.pass([slice], into: picture, load: load, label: "Viewport.Ink", graph: &graph))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension viewport_level {
    public init(
        _ field: viewport_field, as kind: viewport_line_flags, on plane: viewport_plane = viewport_plane(), toward light: SIMD4<Float> = .zero, first: Float = 0, every interval: Float = .infinity,
        count: UInt32 = 1, cut: UInt32 = 0, material: UInt32 = viewport_every_surface
    ) { self.init(plane: plane, light: light, field: field, kind: kind, first: first, interval: interval, count: count, cut: cut, material: material) }

    fileprivate func placed(in section: ViewportSection, from origin: SIMD3<Double>, shifting shift: SIMD3<Double>) throws(RenderingError) -> Self {
        try RenderingError.require(none: Self.refusals(of: Double(count), at: \.count))
        let last = count <= 1 ? first : first.addingProduct(Float(count - 1), interval)
        try RenderingError.require(first.isFinite && last.isFinite && interval > 0 && kind.rawValue.nonzeroBitCount == 1, .parameters)
        try RenderingError.require(cut <= section.planes.count && (cut == 0 || field == .distance), .region)
        var row = self
        let local = SIMD3<Double>(SIMD3<Float>(plane.origin)) + shift
        let point = SIMD3<Double>(simd_make_float3(light)) + shift
        row.plane = try cut > 0 ? section.planes[Int(cut) - 1].record(from: origin) : plane.with { plane in plane.origin = field == .distance ? packed_float3(SIMD3<Float>(local)) : plane.origin }
        row.light = field == .light && light.w == 1 ? SIMD4(SIMD3<Float>(point), 1) : light
        let valid = field != .light || (row.light.isFinite && (light.w == 0 || light.w == 1))
        try RenderingError.require(valid && (field != .distance || [row.plane.origin, row.plane.across, row.plane.up].allSatisfy { axis in SIMD3<Float>(axis).isFinite }), .parameters)
        return row
    }

    fileprivate func crossings(from least: Float, to most: Float) -> Int {
        func step(_ value: Float, upper: Bool) -> Float {
            let ratio = (value - first) / interval
            let step = upper ? ratio.nextUp : ratio.nextDown
            return value < first ? -1 : interval.isInfinite ? 0 : min(max(0, step.rounded(.down)), Float(count) - 1)
        }
        let valid = interval > 0 && least.isFinite && most.isFinite
        return count == 0 || valid && least == most ? 0 : valid ? max(0, Int(exactly: step(most, upper: true) - step(least, upper: false)) ?? Int(count)) : Int(count)
    }
}

extension viewport_lines { public static let drafted = Self().with { lines in (lines.crease, lines.bias, lines.spacing, lines.steadied) = (.pi / 6, 0.002, 1, 2) } }
