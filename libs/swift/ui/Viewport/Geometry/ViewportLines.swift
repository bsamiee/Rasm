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

        fileprivate func reach(in extent: SIMD2<Float>) throws(RenderingError) -> SIMD2<Float> {
            let value = try VectorStroke(width: width, style: style).margin(in: extent) + (sketch.map { sketch in max(sketch.overshoot, 0) + 4 * abs(sketch.wobble) } ?? 0)
            return isDrawing ? SIMD2(0, value) : SIMD2(value, 0)
        }
    }

    @MemberwiseInit(.public) public struct Rule: Equatable, Sendable {
        public var kinds: viewport_line_flags = .boundary
        public var visible: Pen? = Pen()
        public var hidden: Pen? = nil
        public var within: Pen? = nil
        public var halo: Pen? = nil

        fileprivate var pens: [4 of Pen?] { [visible, hidden, within, halo] }
    }

    private struct Topology: Sendable {
        let record: viewport_topology
        let edges: any MTLBuffer
        let marks: (any MTLBuffer)?
        let attributes: (any MTLBuffer)?
        let reads: [PassResourceUsage]

        init(edges: any MTLBuffer, drawn: UInt32, written: Int, sides: (any MTLBuffer)? = nil, marks: (any MTLBuffer)? = nil, attributes: (any MTLBuffer)? = nil) throws(RenderingError) {
            record = viewport_topology().with { row in
                (row.edges, row.drawn_edges) = (edges.gpuAddress, drawn)
                (row.sides, row.marks, row.attributes) = (sides?.gpuAddress ?? 0, marks?.gpuAddress ?? 0, attributes?.gpuAddress ?? 0)
            }
            self.edges = edges
            self.marks = marks
            self.attributes = attributes
            let access = ResourceAccess.read(stages: .dispatch)
            let rows = try PassResourceUsage(buffer: edges, offset: 0, length: written * MemoryLayout<viewport_edge>.stride, access: access)
            let flags = try marks.map { marks throws(RenderingError) in try PassResourceUsage(buffer: marks, offset: 0, length: Int(drawn) * MemoryLayout<UInt32>.stride, access: access) }
            reads = [rows, flags].compactMap(\.self) + [sides, attributes].compactMap(\.self).map { buffer in PassResourceUsage(resource: buffer, access: access) }
        }

        init(_ mesh: ViewportMesh, marking: (lines: [SIMD2<UInt32>], attributes: [Float])) throws(RenderingError) {
            let (lines, attributes) = marking
            let (device, body, corners) = (mesh.device, mesh.columns, 3 * mesh.triangles)
            let room = corners + lines.count
            let isValued = [0, mesh.vertices].contains(attributes.count) && attributes.allSatisfy(\.isFinite)
            try RenderingError.require(room > 0 && isValued && lines.allSatisfy { pair in pair.max() < mesh.vertices }, .parameters)
            try RenderingError.require(room < Int(UInt32.max), .capacity(room, limit: Int(UInt32.max) - 1))
            self = try withExtendedLifetime(mesh) { () throws(RenderingError) in
                @unsafe func pointer<Row: BitwiseCopyable>(_ address: UInt64) throws(RenderingError) -> UnsafePointer<Row>? {
                    try unsafe ViewportMesh.column(at: address, in: mesh.buffers).map { place throws(RenderingError) in
                        try RenderingError.require(place.buffer.storageMode == .shared, .storageMode(.shared))
                        let start = unsafe place.buffer.contents() + place.offset
                        try RenderingError.require(Int(bitPattern: start).isMultiple(of: MemoryLayout<Row>.alignment), .region)
                        return unsafe UnsafePointer(start.assumingMemoryBound(to: Row.self))
                    }
                }
                let positions: UnsafePointer<packed_float3>? = try unsafe pointer(body.positions)
                let triangles: UnsafePointer<UInt32>? = try unsafe pointer(body.triangles)
                let normals: UnsafePointer<packed_float3>? = try unsafe pointer(body.normals)
                let slots: UnsafePointer<UInt32>? = try unsafe pointer(body.slots)
                let parts: UnsafePointer<UInt32>? = try unsafe pointer(body.parts)
                let edges = try device.buffer(of: viewport_edge.self, count: room, options: .storageModeShared, label: "Viewport.LineEdges")
                let sides = try corners == 0 ? nil : device.buffer(of: UInt32.self, count: corners, options: .storageModeShared, label: "Viewport.LineSides")
                let marks: (any MTLBuffer)? = try lines.isEmpty ? nil : device.buffer(of: UInt32.self, count: room, options: .storageModeShared, label: "Viewport.LineMarks")
                let counts = lines.withUnsafeBufferPointer { pairs in
                    unsafe pairs.withMemoryRebound(to: UInt32.self) { ends in
                        var source = unsafe viewport_mesh(
                            positions: positions, triangles: triangles, lines: ends.baseAddress, normals: normals, slots: slots, parts: parts, vertex_count: UInt32(mesh.vertices),
                            triangle_count: UInt32(mesh.triangles), line_count: UInt32(lines.count), by_vertex: body.by_vertex)
                        return unsafe viewport_edges_write(
                            &source, edges.contents().bindMemory(to: viewport_edge.self, capacity: room), sides?.contents().bindMemory(to: UInt32.self, capacity: corners),
                            marks?.contents().bindMemory(to: UInt32.self, capacity: room))
                    }
                }
                try RenderingError.require(counts.written > 0 && counts.drawn <= counts.written && counts.written <= room, .parameters)
                let values: (any MTLBuffer)? = try attributes.isEmpty ? nil : device.buffer(copying: attributes.span, label: "Viewport.LineAttributes")
                return try Self(edges: edges, drawn: counts.drawn, written: Int(counts.written), sides: sides, marks: marks, attributes: values)
            }
        }
    }

    public private(set) var meshes: [ViewportMesh]

    private let topologies: [Topology]

    public init(_ drawings: [Self]) { (meshes, topologies) = (drawings.flatMap(\.meshes), drawings.flatMap(\.topologies)) }

    public init(_ lines: [[SIMD3<Float>]], from origin: SIMD3<Double> = .zero, on device: any MTLDevice) throws(RenderingError) {
        let none = UInt32(viewport_none)
        let count = lines.reduce(0) { count, line in count + line.count }
        try RenderingError.require(count < Int(viewport_turning), .capacity(count, limit: Int(viewport_turning) - 1))
        let edges = count - lines.count { line in !line.isEmpty }
        try RenderingError.require(origin.isFinite && edges > 0, .parameters)
        let places = try device.vectors(lines.joined(), count: count, label: "Viewport.LinePoints")
        let starts = lines.lazy.reductions(UInt32.zero) { offset, line in offset + UInt32(line.count) }
        let runs = starts.adjacentPairs().lazy.map { first, end -> Range<UInt32> in first..<end }
        let pairs = runs.lazy.map { $0.adjacentPairs() }.joined()
        let connections = try device.buffer(writing: edges, as: viewport_edge.self, label: "Viewport.LineEdges") { output in
            pairs.forEach { ends in output.append(viewport_edge(ends: ends, faces: (none, none))) }
        }
        let mesh = try ViewportMesh(positions: places, from: origin)
        (meshes, topologies) = ([mesh], [try Topology(edges: connections, drawn: UInt32(edges), written: edges)])
    }

    public init(of meshes: [ViewportMesh], marking marks: (Int, ViewportMesh) -> (lines: [SIMD2<UInt32>], attributes: [Float]) = { _, _ in ([], []) }) throws(RenderingError) {
        let device = try RenderingError.require(meshes.first?.device, or: .unmet(.requiredInput))
        try RenderingError.require(meshes.allSatisfy { mesh in mesh.device === device }, .sameDevice)
        self.meshes = meshes
        topologies = try meshes.enumerated().map { index, mesh throws(RenderingError) in try Topology(mesh, marking: marks(index, mesh)) }
    }

    public mutating func place(_ mesh: ViewportMesh, at index: Int) throws(RenderingError) {
        try RenderingError.require(meshes.indices.contains(index), .region)
        try RenderingError.require(meshes[index].sharesGeometry(with: mesh), .parameters)
        meshes[index] = mesh
    }
}

// --- [SAMPLES] -------------------------------------------------------------------------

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
        private let baseline: SIMD4<Float>
        private let near: Float
        private let spacing: Float

        init(of view: shading_camera_view, margin: Float, reach: Float, spacing: Float) throws(RenderingError) {
            let (lens, depth) = (view.camera.lens, view.depth)
            clip = try view.clipFromScene
            let rows = clip.transpose
            extent = SIMD2(Float(lens.width), Float(lens.height))
            let axes = view.camera.view_to_world.rows
            let step = lens.size / extent
            let screen = SIMD2(simd.length(simd_make_float3(axes.0) * step.x), simd.length(simd_make_float3(axes.1) * step.y))
            (wide, aside) = (1 + 2 * margin / extent, 2 * reach / (extent * screen))
            try RenderingError.require(wide.isFinite && aside.isFinite && screen.isFinite && spacing.isFinite && spacing > 0, .parameters)
            near = depth.reciprocal == 0 ? min(depth.offset, depth.offset + depth.scale) : 1 / max(depth.offset, depth.offset + depth.scale)
            eye = simd_make_float3(axes.3)
            forward = -simd_make_float3(axes.2)
            sizes = SIMD4(simd.length(simd_make_float3(rows[0])), simd.length(simd_make_float3(rows[1])), simd.length(simd_make_float3(rows[3])), simd.length(forward))
            baseline = sizes * simd.length(eye) + SIMD4(1, 1, 0, abs(near))
            self.spacing = spacing
        }

        func projected(_ point: SIMD3<Float>) -> SIMD4<Float> {
            let at = clip * SIMD4(point, 1)
            return SIMD4(at.x, at.y, at.w, simd.dot(point - eye, forward) - near)
        }

        func samples(_ first: SIMD4<Float>, _ second: SIMD4<Float>, _ third: SIMD4<Float>? = nil, reach: Float) -> Int {
            let magnitude = pointwiseMax(simd.abs(first), pointwiseMax(simd.abs(second), simd.abs(third ?? first)))
            let error = (baseline + sizes * reach + magnitude) * Self.rounding
            let saturated = Int(viewport_most_samples)
            func inside(_ point: SIMD4<Float>) -> SIMD4<Float> {
                let side = (point.z + error.z) * wide + aside
                let radius = side + error.lowHalf + (simd.abs(point.z * wide) + aside) * Self.rounding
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
                let slack = (error.lowHalf + simd.abs(share) * error.z) / depth
                return depth > 0 ? SIMD4(lowHalf: slack - share, highHalf: slack + share) : SIMD4(repeating: .infinity)
            }
            func edge(_ start: SIMD4<Float>, _ end: SIMD4<Float>) -> SIMD4<Float> {
                let (head, tail) = third == nil ? (inside(start), inside(end)) : (SIMD4<Float>.zero, SIMD4<Float>.zero)
                let (from, to) = (entry(start.w, end.w, head, tail), entry(end.w, start.w, tail, head))
                let outside = max(start.w, end.w) + error.w < 0 || from + to > 1 || pointwiseMax(head, tail).min() < 0
                return outside ? SIMD4(repeating: -.infinity) : pointwiseMax(projected(simd.mix(start, end, t: from)), projected(simd.mix(end, start, t: to)))
            }
            let pair = edge(first, second)
            let box = third.map { last in pointwiseMax(pair, pointwiseMax(edge(first, last), edge(second, last))) } ?? pair
            let depth = min(first.z, second.z, third?.z ?? first.z) - error.z
            let visibleDepth = depth > 0 ? depth : near - error.w - error.z
            func covering(_ bounds: SIMD4<Float>) -> Int {
                let limit = wide + (aside + error.lowHalf + wide * error.z) / visibleDepth
                let length = pointwiseMin(bounds.lowHalf, limit) + pointwiseMin(bounds.highHalf, limit)
                let span = pointwiseMax(length + Self.rounding * limit, .zero) * extent / 2
                let count = (simd.length(span) * (1 + Self.rounding) / spacing).rounded(.up)
                return length.min() < -Self.rounding * limit.max() ? 1 : count < Float(saturated) ? max(1, Int(count)) : saturated
            }
            let finite = first.isFinite && second.isFinite && third?.isFinite != false && error.isFinite
            let outside = finite && box.max() == -.infinity
            let measurable = finite && box.isFinite && visibleDepth > 0
            return outside ? 1 : measurable ? covering(box) : saturated
        }
    }

    private struct Capacity {
        let segments: Int
        let samples: Int
        let pieces: Int
        let longest: Int

        static let empty = Self(segments: 0, samples: 0, pieces: 0, longest: 0)

        func adding(_ other: Self, after preceding: Int = 0) -> Self {
            let sum = min(pieces + other.pieces, Int(UInt32.max))
            return Self(
                segments: min(segments + other.segments, Int(UInt32.max)), samples: min(samples + other.samples, Int(UInt32.max)), pieces: sum,
                longest: max(longest, min(preceding + other.longest, sum)))
        }
    }

    private func capacity(
        of body: viewport_body, at index: Int, in window: Window, levels: [viewport_level], kinds: viewport_line_flags, stations: Int, tolerance: Float
    ) throws(RenderingError) -> Capacity {
        let (mesh, topology) = (meshes[index], topologies[index])
        let open = kinds.contains(.boundary)
        let folded = !kinds.isDisjoint(with: [.contour, .crease]) || body.parts != 0 && kinds.contains(.object) || body.slots != 0 && kinds.contains(.material)
        let marked = kinds.contains(.mark) && topology.marks != nil
        let edgeCount = marked || open || folded && mesh.triangles > 0 ? Int(topology.record.drawn_edges) : 0
        let faces = levels.contains { level in level.field != .attribute || topology.attributes != nil } ? mesh.triangles : 0
        let vertices = edgeCount + faces > 0 ? mesh.vertices : 0
        let axes = mesh.axes
        let (start, size) = (SIMD3<Float>(body.origin), simd.length(SIMD3(simd.length(axes[0]), simd.length(axes[1]), simd.length(axes[2]))))
        let offset = simd.length(start)
        let points = try unsafe mesh.withRows(at: body.positions, count: vertices, of: packed_float3.self) { positions throws(RenderingError) in
            try positions.indices.map { index throws(RenderingError) in
                let point = SIMD3<Float>(positions[index])
                let scene = axes * point + start
                let reach = size * simd.length(point) + offset
                try RenderingError.require(scene.isFinite && reach.isFinite, .parameters)
                return (projected: window.projected(scene), placed: SIMD4(scene, reach))
            }
        }
        func room(_ count: Int, _ a: Int, _ b: Int, _ c: Int? = nil) -> Capacity {
            let (first, second, third) = (points[a], points[b], c.map { index in points[index] })
            let reach = max(first.placed.w, second.placed.w, third?.placed.w ?? 0)
            let samples = window.samples(first.projected, second.projected, third?.projected, reach: reach)
            let joints = count * (stations == 0 ? 1 : (samples + stations - 1) / stations)
            return Capacity(segments: count, samples: count * samples, pieces: joints, longest: joints)
        }
        func along(_ edges: Span<viewport_edge>, _ marks: Span<UInt32>) -> Capacity {
            let connected = mesh.triangles > 0 || topology.marks != nil
            return edges.indices.reduce((total: Capacity.empty, chain: 0)) { runs, index in
                let edge = edges[index]
                let paired = edge.faces.0 != UInt32(viewport_none) && edge.faces.1 != UInt32(viewport_none)
                let draws = (paired ? folded : open) || (!marks.isEmpty && marks[index] != 0)
                let count = paired && kinds.contains(.contour) ? 3 : 1
                let next = draws ? room(count, Int(edge.ends.0), Int(edge.ends.1)) : .empty
                let preceding = connected || index == 0 || edges[index - 1].ends.1 == edge.ends.0 ? runs.chain : 0
                return (runs.total.adding(next, after: preceding), min(preceding + next.pieces, Int(UInt32.max)))
            }.total
        }
        let lines = try unsafe topology.edges.withRows(of: viewport_edge.self, count: edgeCount) { edges throws(RenderingError) in
            switch topology.marks {
            case let buffer? where marked && !(open && folded): try unsafe buffer.withRows(of: UInt32.self, count: edges.count) { marks in along(edges, marks) }
            default: along(edges, Span())
            }
        }
        let planes = levels.filter { level in level.field == .distance }.map { level in
            let origin = SIMD3<Float>(level.plane.origin)
            let normal = simd.cross(SIMD3<Float>(level.plane.across), SIMD3<Float>(level.plane.up))
            let shift = level.cut == 0 ? 0 : tolerance
            let slope = simd.length(normal) * Window.rounding
            let slack = simd.length(origin) * slope + shift * Window.rounding
            return (level: level, origin: origin, normal: normal, slope: slope, slack: slack, shift: shift)
        }
        let attributes = levels.filter { level in level.field == .attribute }
        let cosine = levels.reduce(0) { count, level in level.field == .facing || level.field == .light ? count + level.crossings(from: -1 - Window.rounding, to: 1 + Window.rounding) : count }
        return try unsafe mesh.withRows(at: body.triangles, count: 3 * faces, of: UInt32.self) { corners throws(RenderingError) in
            func crossing(_ values: Span<Float>) -> Capacity {
                (0..<faces).reduce(lines) { held, face in
                    let (a, b, c) = (Int(corners[3 * face]), Int(corners[3 * face + 1]), Int(corners[3 * face + 2]))
                    let reach = max(points[a].placed.w, points[b].placed.w, points[c].placed.w)
                    let measured = planes.reduce(cosine) { count, plane in
                        func value(_ vertex: Int) -> Float { simd.dot(plane.normal, simd_make_float3(points[vertex].placed) - plane.origin) + plane.shift }
                        let (x, y, z) = (value(a), value(b), value(c))
                        let slack = plane.slack + plane.slope * reach
                        return count + plane.level.crossings(from: min(x, y, z) - slack, to: max(x, y, z) + slack)
                    }
                    let count =
                        values.isEmpty
                        ? measured : attributes.reduce(measured) { count, level in count + level.crossings(from: min(values[a], values[b], values[c]), to: max(values[a], values[b], values[c])) }
                    return count == 0 ? held : held.adding(room(count, a, b, c), after: held.pieces)
                }
            }
            return switch topology.attributes {
            case let buffer? where !attributes.isEmpty: try unsafe buffer.withRows(of: Float.self, count: vertices) { values in crossing(values) }
            default: crossing(Span())
            }
        }
    }
}

// --- [DRAWING] -------------------------------------------------------------------------

extension ViewportLines {
    public func drafted(
        shown: [UInt32]? = nil, by rules: [Rule] = [Rule()], at levels: [viewport_level] = [], levelOrigin: SIMD3<Double>? = nil, cut section: ViewportSection = ViewportSection(),
        behind surface: ViewportSurfaces? = nil, from camera: ViewportCamera? = nil, as lines: viewport_lines = .drafted, fadingStations: UInt32 = 8, on page: vector_page = vector_page(),
        heights: (any MTLTexture)? = nil, into picture: any MTLTexture, load: MTLLoadAction = .load
    ) -> Pass {
        .recorded("Viewport.Lines", filling: picture) { graph throws(RenderingError) in
            let (indices, instances) = try ViewportMesh.instances(shown, in: meshes, on: picture.device)
            let bodyLimit = picture.device.maxBufferLength / MemoryLayout<viewport_body>.stride
            try RenderingError.require(instances.count <= bodyLimit, .capacity(instances.count, limit: bodyLimit))
            try RenderingError.require(none: viewport_lines.refusals(of: Double(rules.count), at: \.pens))
            try surface?.points.requireGrid(over: picture)
            try surface?.identities?.requireFormat(.rg32Uint)
            try RenderingError.requireMatchingExtent([surface?.identities].compactMap(\.self), picture)
            let camera = try RenderingError.require(camera ?? surface?.camera, or: .unmet(.requiredInput))
            let (view, extent) = (try camera.views(over: picture.extent), SIMD2<Float>(picture.extent))
            let lens = view.whole.camera.lens
            let dimensions = SIMD2(Float(lens.width), Float(lens.height))
            let pens = rules.flatMap { rule in
                let row = rule.pens
                return row.indices.lazy.map { index in row[index]?.scaled(across: camera.pixel, of: dimensions) }
            }
            let reach = try pens.folded(from: SIMD2<Float>.zero) { held, pen throws(RenderingError) in pointwiseMax(held, try pen?.reach(in: extent) ?? .zero) }
            let style = lines.held
            let (margin, wide, spacing) = (max(reach.x + 2, style.margin), max(reach.y, style.reach), viewport_lines.held(lines.spacing / camera.pixel, at: \.spacing))
            let cut = try section.record(seen: view.local, from: camera.origin)
            let kinds = rules.reduce(viewport_line_flags()) { held, rule in held.union(rule.kinds) }
            let planeCount: UInt32 = kinds.contains(.cut) ? cut.cut.count : 0
            let missing = (1..<(planeCount + 1)).compactMap { (index: UInt32) -> viewport_level? in levels.contains { $0.cut == index } ? nil : viewport_level(.distance, as: .cut, cut: index) }
            let requested = levels + missing
            try RenderingError.require(none: viewport_lines.refusals(of: Double(requested.count), at: \.levels))
            let shift = levelOrigin.map { origin in origin - camera.origin } ?? .zero
            let active = try requested.map { level throws(RenderingError) in try level.placed(in: section, from: camera.origin, shifting: shift) }.filter { level in
                level.count > 0 && kinds.contains(level.kind)
            }
            let window = try Window(of: view.local, margin: margin, reach: wide, spacing: spacing)
            let isFading = pens.contains { pen in (pen?.sketch?.fading ?? 0) > 0 }
            let stations = min(Int(lines.stations == 0 && isFading ? fadingStations : lines.stations), Int(viewport_most_samples))
            let selected = try indices.map { index throws(RenderingError) in
                let mesh = meshes[index]
                let body = try mesh.placed(from: camera.origin)
                let space = try capacity(of: body, at: index, in: window, levels: active, kinds: kinds, stations: stations, tolerance: cut.tolerance)
                let count = SIMD3(Int(topologies[index].record.drawn_edges), mesh.triangles, mesh.vertices)
                return (index: index, body: body, space: space, count: count)
            }
            let order = instances.isEmpty ? selected.indices : instances.indices
            let rowsInOrder = order.lazy.map { offset in selected[instances.isEmpty ? offset : Int(instances[offset])] }
            let room = rowsInOrder.reduce(Capacity.empty) { room, row in room.adding(row.space) }
            let (segments, samples, total) = (max(1, room.segments), max(1, room.samples), max(1, room.pieces))
            let depth = view.local.depth
            let signed = depth.reciprocal == 0 && -style.bias * min(depth.offset, depth.offset + depth.scale) >= 0x1p20
            let runs = surface == nil && section.planes.isEmpty && !signed ? segments : samples
            let limit = Int(UInt32.max) - 1
            let starts = Array(rowsInOrder.reductions(SIMD3<Int>.zero) { sum, row in (sum &+ row.count).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: limit + 1)) })
            let whole = starts[rowsInOrder.count]
            try RenderingError.require(segments <= Int(viewport_most_segments), .capacity(segments, limit: Int(viewport_most_segments)))
            try RenderingError.require(samples <= limit / 2, .capacity(samples, limit: limit / 2))
            try RenderingError.require(whole.x + whole.y <= limit && whole.z <= limit / rules.count, .parameters)

            let none = UInt32(viewport_none)
            let firsts = pens.reductions(0) { first, pen in first + (pen.map { pen in 1 + pen.materials.count } ?? 0) }
            try RenderingError.require(firsts[pens.count] <= limit, .capacity(firsts[pens.count], limit: limit))
            let perRule = pens.count / rules.count
            let rows = rules.enumerated().map { index, rule -> viewport_pen in
                let first = perRule * index
                let halo = first + perRule - 1
                func stroke(_ row: Int) -> viewport_pen_stroke {
                    let materials = pens[row]?.materials.count ?? 0
                    return viewport_pen_stroke(
                        stroke: pens[row] == nil ? none : UInt32(row), beneath: rule.halo == nil ? none : UInt32(halo), beneath_paint: (rule.halo?.color.w ?? 0) > 0 ? UInt32(firsts[halo]) : none,
                        paint: UInt32(firsts[row] + min(materials, 1)), paints: UInt32(materials))
                }
                return viewport_pen(kinds: rule.kinds, visible: stroke(first), hidden: stroke(first + 1), within: stroke(first + 2))
            }
            let placed = zip(rowsInOrder, starts).map { item, start in
                topologies[item.index].record.with { row in (row.first_edge, row.first_triangle, row.first_vertex) = (UInt32(start.x), UInt32(start.y), UInt32(start.z)) }
            }
            let settings = style.with { row in
                (row.section, row.bodies, row.pens, row.levels) = (cut, UInt32(rowsInOrder.count), UInt32(rows.count), UInt32(active.count))
                (row.edges, row.triangles, row.vertices) = (UInt32(whole.x), UInt32(whole.y), UInt32(whole.z))
                (row.segments, row.samples, row.joints, row.ribbons) = (UInt32(segments), UInt32(samples), UInt32(total + segments), UInt32(runs))
                (row.spacing, row.margin, row.reach, row.stations) = (spacing, margin, wide, UInt32(stations))
            }

            let bodies: [viewport_body] = rowsInOrder.map(\.body)
            let bodyRows = try graph.scratch.allocate(bodies.span)
            let topologyRows = try graph.scratch.allocate(placed.span)
            let model: [viewport_drawing_role: Pass.Plan.Resource] = [
                .bodies: .buffer(bodyRows.buffer, offset: bodyRows.offset, length: bodyRows.byteCount, accesses: indices.flatMap { index in meshes[index].reads }),
                .topologies: .buffer(topologyRows.buffer, offset: topologyRows.offset, length: topologyRows.byteCount, accesses: indices.flatMap { index in topologies[index].reads })
            ]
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
            var visible = surface?.points.bound(viewport_surface_role.positions, .depths) ?? [:]
            visible[.identities] = surface?.identities
            let inputs = Pass.Plan.Role.numbered(model).merging(surface?.writing(visible) ?? [:]) { model, _ in model }
            try graph.encode(
                unsafe Pass.Plan(viewport_drawing_plan, size: picture.extent, reading: inputs, writing: Pass.Plan.Role.numbered(written), library: EffectLibrary.planLibrary) { arena in
                    unsafe viewport_drawing(lines: settings, pens: arena.copy(rows), levels: arena.buffer(active))
                })

            let paints = pens.compactMap(\.self).flatMap { pen in chain(CollectionOfOne(pen.color), pen.materials) }
            let drawn = try VectorRibbons(
                strokes: pens.map { pen in VectorRibbons.Stroke(width: pen?.width ?? 0, style: pen?.style ?? .standard, sketch: pen?.sketch, medium: pen?.medium) }, paints: paints,
                joined: VectorRibbons.Joined(paths: paths.read, joints: joints.read, distances: distances.read), view: vector_ribbon_view(viewing: view.local, clip: window.clip), page: page,
                heights: heights, gathers: pens.contains { pen in pen?.medium != nil } || paints.contains { paint in paint.w < 1 }, hasHalos: rules.contains { rule in rule.halo != nil })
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
