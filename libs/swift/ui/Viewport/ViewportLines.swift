internal import Algorithms
internal import Containers
internal import Effects
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import Vector
public import VectorLayout
internal import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportLines: Sendable {
    @MemberwiseInit(.public) public struct Pen: Equatable, Sendable {
        public var width: Float = 1
        public var color: SIMD4<Float> = SIMD4(0, 0, 0, 1)
        public var style: VectorStrokeStyle = VectorStrokeStyle(space: .pixels)
        public var sketch: vector_sketch? = nil

        fileprivate func reach(in extent: SIMD2<Float>, pixel: Float) -> Float {
            let stroke = style.record(width: width, firstDash: 0, firstStation: 0)
            let wander: Float = sketch.map { sketch in sketch.overshoot + 4 * sketch.wobble } ?? 0
            let over = vector_stroke_length(value: wander, unit: style.space).pixelLength(in: extent)
            return (vector_stroke_margin(stroke, extent) + over) / (style.space == .pixels ? pixel : 1)
        }

        fileprivate func stroke(across pixel: Float, in medium: vector_medium?) -> VectorRibbons.Stroke {
            let factor = style.space == .pixels ? 1 / pixel : 1
            let drawn = sketch.map { sketch in sketch.with { held in (held.overshoot, held.wobble) = (sketch.overshoot * factor, sketch.wobble * factor) } }
            return VectorRibbons.Stroke(width: width * factor, style: style.scaled(by: factor), sketch: drawn, medium: medium)
        }
    }

    private let origin: SIMD3<Double>
    private let points: [SIMD3<Float>]
    private let edges: [viewport_edge]
    private let positions: any MTLBuffer
    private let connections: any MTLBuffer

    public init(_ lines: [[SIMD3<Float>]], from origin: SIMD3<Double> = .zero, on device: any MTLDevice) throws(RenderingError) {
        let none = UInt32(viewport_none)
        let starts = lines.map(\.count).reductions(0, +)
        let points = lines.flatMap(\.self)
        let edges = zip(lines, starts).flatMap { line, start -> [viewport_edge] in
            (start..<(start + line.count)).adjacentPairs().map { one, other in viewport_edge(ends: (UInt32(one), UInt32(other)), faces: (none, none)) }
        }
        (self.origin, self.points, self.edges) = (origin, points, edges)
        try RenderingError.require(!edges.isEmpty && points.allSatisfy(\.isFinite), .parameters)
        let places = points.map { point in packed_float3(point) }
        positions = try device.buffer(copying: places.span, label: "Viewport.LinePoints")
        connections = try device.buffer(copying: edges.span, label: "Viewport.LineEdges")
    }
}

// --- [SAMPLES]

extension ViewportLines {
    private func samples(through camera: Camera, over extent: SIMD2<Float>, beyond margin: Float, aside: SIMD2<Float>, every spacing: Float) throws(RenderingError) -> Int {
        let (clip, offset) = (try camera.matrix, camera.scene(origin))
        let wide: SIMD2<Float> = 1 + 2 * margin / extent
        let places = points.map { point in clip * SIMD4(point + offset, 1) }
        func within(_ place: SIMD4<Float>) -> SIMD4<Float> {
            let side: SIMD2<Float> = place.w * wide + aside
            return SIMD4(lowHalf: side - place.lowHalf, highHalf: side + place.lowHalf)
        }
        func pixel(_ place: SIMD4<Float>) -> SIMD2<Float> {
            let depth: Float = max(place.w, .leastNormalMagnitude)
            return place.lowHalf / depth * (extent / 2)
        }
        return edges.reduce(0) { (held: Int, edge: viewport_edge) -> Int in
            let (first, last) = (places[Int(edge.ends.0)], places[Int(edge.ends.1)])
            let (heads, tails) = (within(first), within(last))
            let crossings: SIMD4<Float> = heads / (heads - tails)
            let from: Float = SIMD4<Float>.zero.replacing(with: crossings, where: heads .< 0).max()
            let to: Float = SIMD4<Float>.one.replacing(with: crossings, where: tails .< 0).min()
            let (start, end) = (pixel(simd_mix(first, last, SIMD4(repeating: from))), pixel(simd_mix(first, last, SIMD4(repeating: to))))
            let run: Float = from < to ? simd_distance(start, end) / spacing : 0
            return held + 2 + Int(min(Float(viewport_most_samples), run))
        }
    }
}

// --- [DRAWING]

extension ViewportLines {
    public func drafted(
        by pen: Pen = Pen(), hidden: Pen? = nil, behind scene: ViewportSurfaces.Points? = nil, from camera: Camera, pixel: Float = 1, bias: Float = 0.002, spacing: Float = 1, steadied: Int = 2,
        samplesPerJoint: Int? = nil, medium: vector_medium? = nil, page: vector_page = vector_page(), into picture: any MTLTexture, load: MTLLoadAction = .load, graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let pens = [pen, hidden].compactMap(\.self)
        let (view, clip) = (try camera.view(of: picture), try camera.matrix.columns)
        let extent = SIMD2(Float(picture.width), Float(picture.height))
        func reach(inDrawing: Bool) -> Float {
            pens.filter { pen in (pen.style.space == .user || pen.style.space == .drawing) == inDrawing }.map { pen in pen.reach(in: extent, pixel: pixel) }.reduce(0, max)
        }
        let (margin, wide, step) = (reach(inDrawing: false) + 2, reach(inDrawing: true), viewport_lines.held(spacing / pixel, at: \.spacing))
        let samples = try samples(through: camera, over: extent, beyond: margin, aside: 2 * wide / view.camera.lens.size, every: step)
        let requested = samplesPerJoint ?? (pens.contains { ($0.sketch?.fading ?? 0) > 0 } ? 8 : 0)
        let stations = min(Int(viewport_most_samples), max(0, requested))
        let jointRoom = 2 * edges.count + (stations > 0 ? samples / stations : 0)

        // --- [ROWS]

        let none = UInt32(viewport_none)
        func stroke(_ row: Int) -> viewport_pen_stroke { viewport_pen_stroke(stroke: row < pens.count ? UInt32(row) : none, beneath: none, beneath_paint: none, paint: UInt32(row), paints: 0) }
        let row = viewport_pen(kinds: .boundary, visible: stroke(0), hidden: stroke(1), within: stroke(2))
        let settings = viewport_lines(
            section: try ViewportSection().record(seen: view, from: camera.origin), bodies: 1, edges: UInt32(edges.count), triangles: 0, vertices: UInt32(points.count), pens: 1, levels: 0,
            segments: UInt32(edges.count), samples: UInt32(clamping: samples), joints: UInt32(clamping: jointRoom), ribbons: UInt32(clamping: samples), crease: 0, spacing: step, margin: margin,
            bias: bias, steadied: UInt32(clamping: steadied), stations: UInt32(stations), reach: wide
        ).held
        let topology = viewport_topology(edges: connections.gpuAddress, sides: 0, marks: 0, attributes: 0, first_edge: 0, first_triangle: 0, first_vertex: 0, drawn_edges: UInt32(edges.count))
        let reached = [positions, connections].map { buffer in PassResourceUsage(resource: buffer, access: .read(stages: .dispatch)) }
        let reading: [Pass.Plan.Role: Pass.Plan.Resource?] = [
            .init(viewport_drawing_role.bodies): .array([viewport_body(positions: positions.gpuAddress, at: camera.scene(origin))], accesses: reached),
            .init(viewport_drawing_role.topologies): .array([topology], accesses: reached)
        ]
        let joints = try graph.buffer(of: vector_joint.self, count: jointRoom, label: "Viewport.LineJoints")
        let distances = try graph.buffer(of: Float.self, count: jointRoom, label: "Viewport.LineDistances")
        let paths = try graph.buffer(of: vector_ribbon_path.self, count: edges.count, label: "Viewport.LinePaths")
        let ribbons = try graph.buffer(of: vector_ribbon.self, count: samples, label: "Viewport.LineRibbons")
        let started = [UInt32](repeating: 0, count: MemoryLayout<viewport_line_counts>.stride / MemoryLayout<UInt32>.stride) + [1, 1]
        let counts = try graph.scratch.allocate(started.span)
        let written: [Pass.Plan.Role: Pass.Plan.Resource] = [
            .init(viewport_drawing_role.joints): .buffer(joints), .init(viewport_drawing_role.distances): .buffer(distances), .init(viewport_drawing_role.paths): .buffer(paths),
            .init(viewport_drawing_role.ribbons): .buffer(ribbons), .init(viewport_drawing_role.counts): .buffer(counts.buffer, offset: counts.offset)
        ]
        let found = Pass.Plan(
            size: SIMD2(picture.width, picture.height), reading: reading.merging(scene.map { [$0.role: .texture($0.texture)] } ?? [:]) { _, scene in scene }, writing: written,
            library: ViewportSurfaces.library
        ) { request, storage, size, refusal in
            withUnsafePointer(to: row) { row in
                unsafe withUnsafePointer(to: viewport_drawing(lines: settings, pens: row, levels: nil)) { drawing in unsafe viewport_drawing_plan(drawing, request, storage, size, refusal) }
            }
        }

        // --- [INK]

        let drawn = VectorRibbons(
            strokes: pens.map { pen in pen.stroke(across: pixel, in: medium) }, paints: pens.map(\.color),
            joined: VectorRibbons.Joined(paths: .buffer(paths), joints: .buffer(joints), distances: .buffer(distances)),
            view: vector_ribbon_view(transform: packed_float4x4(rows: (clip.0, clip.1, clip.2, clip.3)), extent: extent, scale: extent.y / view.camera.lens.size.y, nearest: 0x1p-20, moving: 1),
            page: page, gathers: medium != nil || pens.contains { pen in pen.color.w < 1 })
        let grid = Pass.MeshGrid.indirect(arguments: counts.buffer, offset: counts.offset + (MemoryLayout<viewport_line_counts>.offset(of: \.drawn) ?? 0))
        return [.plan(found), try drawn.pass([(ribbons: .buffer(ribbons), grid: grid)], into: picture, load: load, label: "Viewport.Ink", graph: &graph)]
    }
}
