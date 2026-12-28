internal import Algorithms
public import Effects
internal import IdentifiedCollections
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization
public import Vector
public import VectorLayout
public import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ModelPen: Equatable, Sendable {
    public enum Ink: Equatable, Sendable {
        case color(SIMD4<Float>)
        case material(darkened: Float = 0, opacity: Float = 1)

        fileprivate func colors(of materials: [SIMD4<Float>]) -> [SIMD4<Float>] {
            switch self {
            case .color(let color): return [color]
            case .material(let share, let opacity):
                let light: Float = 1 - min(max(share, 0), 1)
                let kept = SIMD4<Float>(light, light, light, opacity)
                return materials.map { color in color * kept } + [kept]
            }
        }
    }

    @MemberwiseInit(.public) public struct Halo: Equatable, Sendable {
        public var width: Float
        public var color: SIMD4<Float>? = nil
    }

    @MemberwiseInit(.public) public struct Stroke: Equatable, Sendable {
        public var width: Float = 1
        public var ink: Ink = .color(SIMD4(0, 0, 0, 1))
        public var style: VectorStrokeStyle = VectorStrokeStyle(space: .pixels)
        public var sketch: vector_sketch? = nil
        public var halo: Halo? = nil

        fileprivate var reach: Float {
            let ends: [Float] = [style.start, style.end].map { end in end.reach + 2 * end.arrow.sum() }
            let beside: Float = halo?.width ?? 0
            let wander: Float = sketch.map { sketch in sketch.overshoot + 4 * sketch.wobble } ?? 0
            return width / 2 + beside + abs(style.offset) + ends.reduce(0, max) + wander
        }
    }

    @Init(label: "_") public var kinds: viewport_line_flags
    public var visible: Stroke? = Stroke()
    public var hidden: Stroke? = nil
    public var within: Stroke? = nil

    fileprivate var strokes: [Stroke?] { [visible, hidden, within] }
}

public enum ModelLevel: Equatable, Sendable {
    public enum Lamp: Equatable, Sendable {
        case toward(SIMD3<Double>)
        case at(SIMD3<Double>)
    }

    case height(over: ModelPlane, every: Float, on: ModelMaterial.ID? = nil)
    case value(ClosedRange<Float>, every: Float)
    case shade(Lamp)
}

@MemberwiseInit(.public) public struct ModelLines: Equatable, Sendable {
    @Init(label: "_") public var pens: [ModelPen]
    public var levels: [ModelLevel] = []
    public var crease: Float = 0.5
    public var bias: Float = 0.002
    public var spacing: Float = 1
    public var steadied: Int = 2
    public var medium: vector_medium? = nil
    public var page: vector_page = vector_page()
}

// --- [RECORDS] -------------------------------------------------------------------------

extension viewport_level {
    fileprivate init(_ field: viewport_field, _ kind: viewport_line_flags, first: Float = 0, every interval: Float = .infinity, count: UInt32 = 1) {
        self.init(plane: viewport_plane(), light: packed_float4(), field: field, kind: kind, first: first, interval: interval, count: count, cut: 0, material: viewport_every_surface)
    }

    fileprivate init(_ field: viewport_field, in range: ClosedRange<Float>, every interval: Float, alone value: Float) throws(RenderingError) {
        let isRepeated = interval.isFinite && interval > 0
        let first = isRepeated ? (range.lowerBound / interval).rounded(.up) * interval : value
        let steps: Float = max(((range.upperBound - first) / interval).rounded(.down) + 1, 0)
        let count: Int = isRepeated ? Int(exactly: steps) ?? .max : 1
        let limit = Int(viewport_most_steps)
        try RenderingError.require(count <= limit, .capacity(count, limit: limit))
        self.init(field, .level, first: first, every: isRepeated ? interval : .infinity, count: UInt32(count))
    }
}

extension ModelLevel {
    fileprivate func record(of scene: ModelScene, over bounds: BoundingBox, from camera: Camera) throws(RenderingError) -> viewport_level? {
        switch self {
        case .height(_, _, let material?) where scene.number(of: material) == nil: return nil
        case .height(let plane, let interval, let material):
            let (span, start) = (bounds.span(along: plane.normal), simd_dot(plane.origin, plane.normal))
            let range: ClosedRange<Float> = bounds.isEmpty ? 0...0 : Float(span.least - start)...Float(span.most - start)
            return try viewport_level(.distance, in: range, every: interval, alone: 0).with { level in
                (level.plane, level.material) = (plane.record(from: camera.origin), material.flatMap(scene.number) ?? viewport_every_surface)
            }
        case .value(let range, let interval): return try viewport_level(.attribute, in: range, every: interval, alone: range.lowerBound)
        case .shade(.toward(let direction)): return viewport_level(.light, .shade).with { level in level.light = packed_float4(SIMD4(SIMD3<Float>(simd_normalize(direction)), 0)) }
        case .shade(.at(let place)): return viewport_level(.light, .shade).with { level in level.light = packed_float4(SIMD4(camera.scene(place), 1)) }
        }
    }
}

extension ModelLines {
    var refusals: [RenderingError.Refusal] {
        let strokes = pens.flatMap(\.strokes).compactMap(\.self)
        let parts: [[RenderingError.Refusal]] = [
            viewport_lines.refusals(of: crease, at: \.crease), viewport_lines.refusals(of: bias, at: \.bias), medium.refusals, strokes.flatMap(\.style.refusals), strokes.flatMap(\.sketch.refusals)
        ]
        return parts.flatMap(\.self)
    }

    private var kinds: viewport_line_flags { pens.reduce(into: []) { held, pen in held.formUnion(pen.kinds) } }

    fileprivate func levels(of scene: ModelScene, cut section: ModelSection, from camera: Camera) throws(RenderingError) -> [viewport_level] {
        let cuts = kinds.contains(.cut) ? section.planes.indices.map { plane in viewport_level(.distance, .cut).with { level in level.cut = UInt32(plane + 1) } } : []
        let contours = kinds.contains(.contour) ? [viewport_level(.facing, .contour)] : []
        let bounds = scene.bounds
        let stated = try levels.map { level throws(RenderingError) in try level.record(of: scene, over: bounds, from: camera) }
        return cuts + contours + stated.compactMap(\.self)
    }

    var drawsLoose: Bool { pens.contains { pen in pen.visible != nil && !pen.kinds.isDisjoint(with: [.boundary, .mark]) } }

    fileprivate func reach(in space: vector_width_space) -> Float { pens.flatMap(\.strokes).compactMap(\.self).filter { stroke in stroke.style.space == space }.map(\.reach).reduce(0, max) }

    func reach(across pixel: Float) -> Float { reach(in: .pixels) / pixel + 2 }

    fileprivate var stations: UInt32 { pens.flatMap(\.strokes).contains { stroke in (stroke?.sketch?.fading ?? 0) > 0 } ? 8 : 0 }
}

private struct PenRows {
    let pens: [viewport_pen]
    let strokes: [VectorRibbons.Stroke]
    let paints: [SIMD4<Float>]
    let gathers: Bool

    init(_ lines: ModelLines, materials: [SIMD4<Float>], pixel: Float) {
        let none = UInt32(vector_shape.absentIndex)
        let slots = lines.pens.flatMap(\.strokes)
        let stated = slots.compactMap(\.self)
        let colors = stated.map { stroke in stroke.ink.colors(of: materials) }
        let rows: [Int] = slots.reductions(0) { count, slot in slot == nil ? count : count + 1 }
        let firsts: [Int] = colors.reductions(0) { count, colors in count + colors.count }
        func drawn(_ stroke: ModelPen.Stroke, widened: Float) -> VectorRibbons.Stroke {
            let factor = stroke.style.space == .pixels ? 1 / pixel : 1
            let sketch = stroke.sketch.map { sketch in
                var held = sketch
                (held.overshoot, held.wobble) = (sketch.overshoot * factor, sketch.wobble * factor)
                return held
            }
            return VectorRibbons.Stroke(width: (stroke.width + 2 * widened) * factor, style: stroke.style.scaled(by: factor), sketch: sketch, medium: lines.medium)
        }
        let records = slots.enumerated().map { index, slot in
            slot.map { stroke in
                let row = rows[index]
                return viewport_pen_stroke(
                    stroke: UInt32(row), beneath: stroke.halo == nil ? none : UInt32(stated.count + row), beneath_paint: stroke.halo?.color == nil ? none : UInt32(firsts[stated.count] + row),
                    paint: UInt32(firsts[row]), paints: colors[row].count > 1 ? UInt32(colors[row].count) : 0)
            } ?? viewport_pen_stroke(stroke: none, beneath: none, beneath_paint: none, paint: 0, paints: 0)
        }
        pens = lines.pens.enumerated().map { index, pen in viewport_pen(kinds: pen.kinds, visible: records[3 * index], hidden: records[3 * index + 1], within: records[3 * index + 2]) }
        strokes = stated.map { stroke in drawn(stroke, widened: 0) } + stated.map { stroke in drawn(stroke, widened: stroke.halo?.width ?? 0) }
        paints = colors.flatMap(\.self) + stated.map { stroke in stroke.halo?.color ?? .zero }
        gathers = lines.medium != nil || stated.contains { stroke in stroke.halo != nil } || paints.contains { color in color.w < 1 }
    }
}

private struct ModelOutline: Sendable {
    let bodies: ModelBodies
    let members: [Int]
    let rows: [viewport_body]
    let totals: SIMD3<Int>
    let placed: any MTLBuffer
    let topologies: any MTLBuffer

    static func holding(_ bodies: ModelBodies, after held: Self?, on device: any MTLDevice) throws(RenderingError) -> Self {
        switch held.flatMap({ held in bodies.moved(since: held.bodies).map { moved in (held: held, moved: Set(moved)) } }) {
        case let known? where known.moved.isEmpty: return known.held
        case let known?:
            let rows = zip(known.held.members, known.held.rows).map { index, row in known.moved.contains(index) ? bodies.outline(of: index) : row }
            return Self(
                bodies: bodies, members: known.held.members, rows: rows, totals: known.held.totals, placed: try device.buffer(copying: rows.span, label: "Viewport.OutlinedBodies"),
                topologies: known.held.topologies)
        case nil:
            let objects = bodies.scene.objects
            let members = objects.indices.filter { index in !objects[index].isHidden && objects[index].mesh.edgeCount > 0 }
            let sizes = members.map { index in SIMD3(objects[index].mesh.drawnEdgeCount, objects[index].mesh.triangleCount, objects[index].mesh.vertexCount) }
            let starts = sizes.reductions(SIMD3<Int>.zero) { start, own in start &+ own }
            let rows = members.map { index in bodies.outline(of: index) }
            let topologies = zip(members, starts).map { index, start in objects[index].mesh.topology(after: start) }
            return Self(
                bodies: bodies, members: members, rows: rows, totals: starts[members.count], placed: try device.buffer(copying: rows.span, label: "Viewport.OutlinedBodies"),
                topologies: try device.buffer(copying: topologies.span, label: "Viewport.Topologies"))
        }
    }
}

// --- [ROOM] ----------------------------------------------------------------------------

private struct LineRoom: Equatable, Sendable {
    let segments: Int
    let samples: Int
    let joints: Int
    let ribbons: Int

    static func starting(edges: Int) -> Self {
        let segments = min(max(edges / 2, 1 << 15), 1 << 18)
        return Self(segments: segments, samples: 8 * segments, joints: 2 * segments, ribbons: segments)
    }

    func holding(_ counts: viewport_line_counts) -> Self {
        let rooms: [(held: Int, needed: UInt32)] = [(segments, counts.segments), (samples, counts.samples), (joints, counts.joints), (ribbons, counts.ribbons)]
        let growth: Int = rooms.map { room in (Int(room.needed) + room.held - 1) / room.held }.reduce(1, max)
        func room(_ held: Int, for needed: UInt32) -> Int {
            let wanted = needed == 0 && growth > 1 ? held * growth : Int(needed)
            return wanted > held / 4 * 3 ? min(2 * wanted, 1 << 30) : held
        }
        return Self(
            segments: min(room(segments, for: counts.segments), Int(viewport_most_segments)), samples: room(samples, for: counts.samples), joints: room(joints, for: counts.joints),
            ribbons: room(ribbons, for: counts.ribbons))
    }
}

private struct LineRows: Sendable {
    private static let words = MemoryLayout<viewport_line_counts>.stride / MemoryLayout<UInt32>.stride

    let room: LineRoom
    let joints: any MTLBuffer
    let distances: any MTLBuffer
    let paths: any MTLBuffer
    let ribbons: any MTLBuffer
    private var counts: any MTLBuffer
    private var earlier: [any MTLBuffer] = []

    init(_ room: LineRoom, on device: any MTLDevice) throws(RenderingError) {
        self.room = room
        joints = try device.buffer(of: vector_joint.self, count: room.joints, label: "Viewport.LineJoints")
        distances = try device.buffer(of: Float.self, count: room.joints, label: "Viewport.LineDistances")
        paths = try device.buffer(of: vector_ribbon_path.self, count: room.segments, label: "Viewport.LinePaths")
        ribbons = try device.buffer(of: vector_ribbon.self, count: room.ribbons, label: "Viewport.LineRibbons")
        counts = try Self.counts(on: device)
    }

    private static func counts(on device: any MTLDevice) throws(RenderingError) -> any MTLBuffer {
        try device.buffer(copying: ([UInt32](repeating: 0, count: words) + [1, 1, 1, 0]).span, label: "Viewport.LineCounts")
    }

    func recounted() throws(RenderingError) -> Self {
        var rows = self
        (rows.counts, rows.earlier) = (try Self.counts(on: counts.device), Array(([counts] + earlier).prefix(4)))
        return rows
    }

    var grid: Pass.MeshGrid { .indirect(arguments: counts, offset: MemoryLayout<viewport_line_counts>.offset(of: \.drawn) ?? 0) }

    var finishing: Pass { .copy(from: counts, to: counts, size: MemoryLayout<UInt32>.stride, sourceOffset: (Self.words + 2) * 4, targetOffset: (Self.words + 3) * 4) }

    var written: Pass.Plan.Resource { .buffer(counts) }

    var isFinished: Bool { Self.found(in: counts) != nil }

    var needed: LineRoom { ([counts] + earlier).lazy.compactMap(Self.found).first.map(room.holding) ?? room }

    private static func found(in counts: any MTLBuffer) -> viewport_line_counts? {
        let held = unsafe UnsafeRawPointer(counts.contents())
        return unsafe held.load(fromByteOffset: (words + 3) * 4, as: UInt32.self) == 1 ? held.load(as: viewport_line_counts.self) : nil
    }
}

// --- [DRAWING] -------------------------------------------------------------------------

final class ModelInk: Sendable {
    struct Drawing: Equatable, Sendable {
        let surfaces: RetainedModel.Surfaces
        let lines: ModelLines
        let size: SIMD2<Int>
        let pixel: Float
    }

    private struct Held: Sendable {
        var bodies: ModelBodies?
        var outline: ModelOutline?
        var rows: LineRows?
        var drawing: Drawing?
    }

    private let state = Mutex(Held())

    func bodies(of scene: ModelScene, from origin: SIMD3<Double>, on device: any MTLDevice) throws(RenderingError) -> ModelBodies {
        try state.withLock { held throws(RenderingError) in
            let bodies = try ModelBodies.standing(held.bodies, for: scene, from: origin, on: device)
            held.bodies = bodies
            return bodies
        }
    }

    private func outline(of bodies: ModelBodies, on device: any MTLDevice) throws(RenderingError) -> ModelOutline {
        try state.withLock { held throws(RenderingError) in
            let outline = try ModelOutline.holding(bodies, after: held.outline, on: device)
            held.outline = outline
            return outline
        }
    }

    func encode(
        _ lines: ModelLines, of bodies: ModelBodies, over surface: SurfacePicture, cut section: ModelSection, as drawing: Drawing? = nil, into picture: any MTLTexture, graph: inout PassGraph
    ) throws(RenderingError) -> Bool {
        switch lines.pens.isEmpty || !bodies.isOutlined {
        case true: return false
        case false: return try inked(lines, of: bodies, over: surface, cut: section, as: drawing, into: picture, graph: &graph)
        }
    }

    private func inked(
        _ lines: ModelLines, of bodies: ModelBodies, over surface: SurfacePicture, cut section: ModelSection, as drawing: Drawing?, into picture: any MTLTexture, graph: inout PassGraph
    ) throws(RenderingError) -> Bool {
        let held = state.withLock(\.self)
        let room = held.rows?.needed ?? LineRoom.starting(edges: bodies.drawnEdgeCount)
        let known = held.rows.flatMap { rows in rows.room == room ? rows : nil }
        let isKnown = known != nil && drawing != nil && drawing == held.drawing
        let stated = PenRows(lines, materials: bodies.scene.materials.map(\.color), pixel: surface.pixel)
        let rows =
            switch (known, isKnown) {
            case (let rows?, true): rows
            case (let rows?, false): try rows.recounted()
            case (nil, _): try LineRows(room, on: picture.device)
            }
        switch isKnown {
        case true: ()
        case false:
            let plan = try plan(lines, as: stated.pens, of: bodies, over: surface, cut: section, into: rows, size: SIMD2(picture.width, picture.height))
            try graph.encode([.plan(plan), rows.finishing], label: "Viewport.Lines")
            graph.onSubmission(of: self) { [self] in state.withLock { held in (held.rows, held.drawing) = (rows, drawing) } }
        }
        let ribbons = try ribbons(rows, drawn: stated, page: lines.page, from: surface.camera, into: picture, graph: &graph)
        try graph.encode(ribbons, label: "Viewport.Ink")
        return drawing == nil ? !(known?.isFinished ?? false) : !(isKnown && rows.isFinished)
    }

    private func plan(
        _ lines: ModelLines, as pens: [viewport_pen], of bodies: ModelBodies, over surface: SurfacePicture, cut section: ModelSection, into rows: LineRows, size: SIMD2<Int>
    ) throws(RenderingError) -> Pass.Plan {
        let outlined = try outline(of: bodies, on: rows.joints.device)
        let levels = try lines.levels(of: bodies.scene, cut: section, from: surface.camera)
        let settings = viewport_lines(
            section: try section.record(in: surface.camera, width: size.x, height: size.y), bodies: UInt32(outlined.rows.count), edges: UInt32(clamping: outlined.totals.x),
            triangles: UInt32(clamping: outlined.totals.y), vertices: UInt32(clamping: outlined.totals.z), pens: UInt32(pens.count), levels: UInt32(levels.count), segments: UInt32(rows.room.segments),
            samples: UInt32(rows.room.samples), joints: UInt32(rows.room.joints), ribbons: UInt32(rows.room.ribbons), crease: lines.crease, spacing: lines.spacing / surface.pixel,
            margin: lines.reach(across: surface.pixel), bias: lines.bias, steadied: UInt32(clamping: lines.steadied), stations: lines.stations, reach: lines.reach(in: .path))
        let reached = bodies.numbering.materials.map { materials in [PassResourceUsage(resource: materials, access: .read(stages: [.dispatch]))] } ?? []
        let seen: [SurfaceRole: Pass.Plan.Resource?] = [
            SurfaceRole(surface.points.role): .texture(surface.points.texture), SurfaceRole(viewport_surface_role.identities): surface.identities.map { texture in .texture(texture) },
            SurfaceRole(viewport_drawing_role.bodies): .buffer(outlined.placed, accesses: reached), SurfaceRole(viewport_drawing_role.topologies): .buffer(outlined.topologies, accesses: [])
        ]
        let written: [SurfaceRole: Pass.Plan.Resource] = [
            SurfaceRole(viewport_drawing_role.joints): .buffer(rows.joints), SurfaceRole(viewport_drawing_role.distances): .buffer(rows.distances),
            SurfaceRole(viewport_drawing_role.paths): .buffer(rows.paths), SurfaceRole(viewport_drawing_role.ribbons): .buffer(rows.ribbons), SurfaceRole(viewport_drawing_role.counts): rows.written
        ]
        return Pass.Plan(reading: seen, writing: written, library: SurfacePicture.library) { [settings, pens, levels] request, storage, size, refusal in
            pens.withUnsafeBufferPointer { pens in
                levels.withUnsafeBufferPointer { levels in
                    unsafe pens.baseAddress.map { pens in
                        unsafe withUnsafePointer(to: viewport_drawing(lines: settings.held, pens: pens, levels: levels.baseAddress)) { drawing in
                            unsafe viewport_drawing_plan(drawing, request, storage, size, refusal)
                        }
                    } ?? 0
                }
            }
        }
    }

    private func ribbons(_ rows: LineRows, drawn stated: PenRows, page: vector_page, from camera: Camera, into picture: any MTLTexture, graph: inout PassGraph) throws(RenderingError) -> Pass {
        let clip = try camera.matrix.columns
        let extent = SIMD2(Float(picture.width), Float(picture.height))
        let view = try vector_ribbon_view(
            transform: metal_packed_float4x4(rows: (clip.0, clip.1, clip.2, clip.3)), extent: extent, scale: extent.y / camera.view(of: picture).camera.lens.size.y, nearest: 0x1p-20, moving: 1)
        return try VectorRibbons(
            strokes: stated.strokes, paints: stated.paints, joined: VectorRibbons.Joined(paths: .buffer(rows.paths), joints: .buffer(rows.joints), distances: .buffer(rows.distances)), view: view,
            page: page, gathers: stated.gathers
        ).pass([(ribbons: .buffer(rows.ribbons), grid: rows.grid)], into: picture, label: "Viewport.Ink", graph: &graph)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfacePicture {
    @discardableResult public func encode(
        _ lines: ModelLines, of scene: ModelScene, cut section: ModelSection = ModelSection(), into picture: any MTLTexture, session: ComputeEffectSession, graph: inout PassGraph
    ) throws(RenderingError) -> Bool {
        let session = try session.turn(in: &graph)
        let ink = try session.resources(of: ModelInk.self, for: session.device.registryID, in: graph) { _ in ModelInk() }
        let bodies = try ink.bodies(of: scene, from: camera.origin, on: session.device)
        bodies.numbering.reside(in: &graph)
        return try ink.encode(lines, of: bodies, over: self, cut: section, into: picture, graph: &graph)
    }
}
