internal import Algorithms
internal import Concurrency
internal import Containers
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ShadingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct VectorPaint: Sendable {
    @MemberwiseInit(.public) public struct Gradient: Sendable {
        public var stops: [vector_stop]
        public var across: metal_wrap_mode_code = .clamp
        public var interpolation: vector_interpolation = .oklab
    }

    public enum Style: Sendable {
        case solid
        case linear(Gradient)
        case radial(Gradient, focus: SIMD2<Float> = .zero, focusRadius: Float = 0)
        case conic(Gradient, sweep: Float = 1)
        case mesh(points: [vector_mesh_point], columns: Int, smoothness: Float = 0, interpolation: vector_interpolation = .oklab)
        case image(any MTLTexture, across: metal_wrap_mode_code = .transparentBlack, down: metal_wrap_mode_code = .transparentBlack)
    }

    public let tint: SIMD4<Float>
    public let style: Style
    public let frame: metal_packed_float3x2

    public var image: (any MTLTexture)? {
        switch style {
        case .image(let texture, _, _): texture
        case .solid, .linear, .radial, .conic, .mesh: nil
        }
    }

    public init(_ style: Style, tint: SIMD4<Float> = .one, frame: metal_packed_float3x2 = .init(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero))) {
        self.tint = tint
        self.style = style
        self.frame = frame
    }

    public init(_ tint: SIMD4<Float> = .one, image: (any MTLTexture)? = nil) { self.init(image.map { .image($0) } ?? .solid, tint: tint) }

    public static func linear(_ gradient: Gradient, from start: SIMD2<Float>, to end: SIMD2<Float>, tint: SIMD4<Float> = .one) -> Self {
        let along = end - start
        let unit = along / max((along * along).sum(), .leastNormalMagnitude)
        return Self(.linear(gradient), tint: tint, frame: .init(rows: (SIMD2(unit.x, -unit.y), SIMD2(unit.y, unit.x), SIMD2(-(start * unit).sum(), start.x * unit.y - start.y * unit.x))))
    }

    public static func radial(_ gradient: Gradient, center: SIMD2<Float>, radius: Float, focus: SIMD2<Float>? = nil, focusRadius: Float = 0, tint: SIMD4<Float> = .one) -> Self {
        let scale = 1 / max(radius, .leastNormalMagnitude)
        return Self(
            .radial(gradient, focus: ((focus ?? center) - center) * scale, focusRadius: focusRadius * scale), tint: tint, frame: .init(rows: (SIMD2(scale, 0), SIMD2(0, scale), -center * scale)))
    }

    public static func conic(_ gradient: Gradient, center: SIMD2<Float>, angle: Float = 0, sweep: Float = 1, tint: SIMD4<Float> = .one) -> Self {
        let (cosine, sine) = (cos(angle), sin(angle))
        return Self(
            .conic(gradient, sweep: sweep), tint: tint,
            frame: .init(rows: (SIMD2(cosine, -sine), SIMD2(sine, cosine), SIMD2(-(center.x * cosine + center.y * sine), center.x * sine - center.y * cosine))))
    }

    fileprivate func record(into tables: inout VectorPaintTables) throws(RenderingError) -> vector_paint {
        var record = vector_paint(
            image: .init(), frame: frame, tint: tint, focus: .zero, focus_radius: 0, sweep: 1, smoothness: 0, first: 0, count: 0, columns: 0, across: .transparentBlack, down: .transparentBlack,
            kind: .solid, interpolation: .oklab, source: 0)
        func ramp(_ gradient: Gradient, _ kind: vector_paint_kind) throws(RenderingError) {
            let count = tables.stops.count + gradient.stops.count
            try RenderingError.require(count <= tables.stopCapacity, .capacity(count, limit: tables.stopCapacity))
            try RenderingError.require(gradient.stops.adjacentPairs().allSatisfy { one, next in one.position <= next.position }, .parameters)
            (record.kind, record.first, record.count) = (kind, UInt32(tables.stops.count), UInt32(gradient.stops.count))
            (record.across, record.interpolation) = (gradient.across, gradient.interpolation)
            tables.stops += gradient.stops
        }
        switch style {
        case .solid: ()
        case .linear(let gradient): try ramp(gradient, .linear)
        case .radial(let gradient, let focus, let focusRadius):
            try ramp(gradient, .radial)
            (record.focus, record.focus_radius) = (focus, focusRadius)
        case .conic(let gradient, let sweep):
            try ramp(gradient, .conic)
            record.sweep = min(max(sweep, 0x1p-20), 1)
        case .mesh(let points, let columns, let smoothness, let interpolation):
            let count = tables.meshPoints.count + points.count
            try RenderingError.require(count <= tables.pointCapacity, .capacity(count, limit: tables.pointCapacity))
            let across = UInt32(exactly: columns) ?? 0
            try RenderingError.require(vector_mesh_drawable(UInt32(points.count), across), .parameters)
            (record.kind, record.first, record.count, record.columns) = (.mesh, UInt32(tables.meshPoints.count), UInt32(points.count), across)
            (record.smoothness, record.interpolation) = (smoothness, interpolation)
            tables.meshPoints += points
        case .image(_, let across, let down): (record.kind, record.across, record.down) = (.image, across, down)
        }
        record.source = record.first
        return ImageGPU.attach(record, [(\.image, image)])
    }

    fileprivate var resolvesMesh: Bool {
        switch style {
        case .mesh(let points, let columns, _, _): !points.isEmpty && vector_mesh_rounds(UInt32(exactly: points.count) ?? 0, UInt32(exactly: columns) ?? 0) == 0
        case .solid, .linear, .radial, .conic, .image: false
        }
    }

}

private struct VectorPaintTables {
    let stopCapacity: Int
    let pointCapacity: Int
    var stops: [vector_stop] = []
    var meshPoints: [vector_mesh_point] = []
}

public struct VectorInk: Sendable {
    public let fillColor: SIMD4<Float>
    public let strokeColor: SIMD4<Float>
}

public struct VectorCoverage: Sendable {
    public let tolerance: Float

    public init(tolerance: Float = 0x1p-9) { self.tolerance = max(1 / Float(vector_view.pixelSteps), tolerance) }
}

extension vector_shape { static let absent = UInt32(absentIndex) }

struct VectorRecords: Sendable {
    var curves: [vector_curve] = []
    var contours: [vector_contour] = []
    var strokes: [vector_stroke] = []
    var shapes: [vector_shape] = []
    var paints: [VectorPaint] = []
    var dashes: [Float] = []
    var widths: [vector_width] = []
    var bodies: [UInt32] = []

    mutating func append(points: [SIMD2<Float>], contours spans: [(count: UInt32, closed: Bool)]) -> UInt32 {
        let first = UInt32(curves.count)
        contours += spans.reductions(vector_contour(first_curve: first, curve_count: 0, closed: 0, length: 0)) { previous, span in
            vector_contour(first_curve: previous.first_curve + previous.curve_count, curve_count: span.count, closed: span.closed ? 1 : 0, length: 0)
        }.dropFirst()
        curves += points.chunks(ofCount: 4).map { vector_curve(from: $0[$0.startIndex], startControl: $0[$0.startIndex + 1], endControl: $0[$0.startIndex + 2], to: $0[$0.startIndex + 3]) }
        return first
    }

    mutating func append(_ style: VectorStrokeStyle, width: Float) -> UInt32 {
        let stroke = vector_stroke(
            width: width, offset: style.offset, miter_limit: style.miterLimit, start_taper: style.startTaper, end_taper: style.endTaper, bristle_width: style.bristleWidth,
            bristle_length: style.bristleLength, dash_phase: style.dashPhase, first_dash: UInt32(dashes.count), dash_count: UInt32(style.dashes.count), first_width: UInt32(widths.count),
            width_count: UInt32(style.widths.count), start_cap: style.startCap, end_cap: style.endCap, join: style.join, space: style.space)
        dashes += style.dashes
        widths += style.widths.sorted { one, other in one.position < other.position }.map { vector_width(position: $0.position, left: $0.left, right: $0.right) }
        return Self.push(stroke, onto: &strokes)
    }

    mutating func append(_ shape: vector_shape) -> UInt32 { Self.push(shape, onto: &shapes) }

    mutating func append(_ paint: VectorPaint) -> UInt32 { Self.push(paint, onto: &paints) }

    private static func push<Element>(_ element: Element, onto elements: inout [Element]) -> UInt32 {
        elements.append(element)
        return UInt32(elements.count - 1)
    }
}

private final class VectorArrangement: Sendable {
    let placements: [vector_placement]
    let storage: vector_storage
    let deepest: UInt32

    init(view: vector_view, records: VectorRecords) {
        var storage = vector_storage()
        let placements = unsafe [vector_placement](unsafeUninitializedCapacity: records.shapes.count) { buffer, count in
            records.shapes.withUnsafeBufferPointer { shapes in
                records.strokes.withUnsafeBufferPointer { strokes in
                    records.dashes.withUnsafeBufferPointer { dashes in
                        storage = shapes.indices.reduce(vector_storage()) { before, index in
                            unsafe vector_arranged(view, shapes.baseAddress, strokes.baseAddress, dashes.baseAddress, buffer.baseAddress, before, UInt32(index))
                        }
                    }
                }
            }
            count = records.shapes.count
        }
        func depth() -> UInt32 {
            let grid = view.tileGrid
            var changes = [UInt32](repeating: 0, count: (Int(grid.x) + 1) * (Int(grid.y) + 1))
            return changes.withUnsafeMutableBufferPointer { changes in
                records.shapes.withUnsafeBufferPointer { shapes in
                    placements.withUnsafeBufferPointer { placed in unsafe vector_deepest_tile(view, shapes.baseAddress, placed.baseAddress, changes.baseAddress) }
                }
            }
        }
        let visible = records.bodies.lazy.filter { index in placements[Int(index)].shown.extent.min() > 0 }
        deepest =
            switch storage.references {
            case 0: 0
            case _ where !vector_drawable(view, storage): 0
            case _ where visible.dropFirst().isEmpty: 1
            default: depth()
            }
        self.placements = placements
        self.storage = storage
    }
}

public final class VectorScene: Sendable {
    public let view: vector_view
    public let pathIndices: [Int]
    public let deduplicatedGeometryCount: Int
    let records: VectorRecords
    fileprivate let arrangement: VectorArrangement

    public var shapes: [vector_shape] { records.shapes }
    public var curves: [vector_curve] { records.curves }
    var images: [any MTLTexture] { Array(records.paints.lazy.compactMap(\.image).uniqued(on: ObjectIdentifier.init)) }
    var imageReads: [PassResourceUsage] { images.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } }

    init(view: vector_view, records: VectorRecords, pathIndices: [Int], uniqueCount: Int) {
        self.view = view
        self.records = records
        self.pathIndices = pathIndices
        deduplicatedGeometryCount = uniqueCount
        arrangement = VectorArrangement(view: view, records: records)
    }

    private init(_ scene: VectorScene, view: vector_view, records: VectorRecords) {
        self.view = view
        self.records = records
        pathIndices = scene.pathIndices
        deduplicatedGeometryCount = scene.deduplicatedGeometryCount
        arrangement = scene.arrangement
    }

    public func path(at position: Int) -> vector_shape { records.shapes[Int(records.bodies[position])] }

    public func withCoverage(_ coverage: VectorCoverage) -> VectorScene {
        var updated = view
        updated.tolerance = coverage.tolerance
        return VectorScene(self, view: updated, records: records)
    }

    public func painted(
        background: SIMD4<Float>? = nil, masks: (_ pathIndex: Int, _ clipIndex: Int, _ opacity: Float) -> VectorPaint? = { _, _, _ in nil },
        _ transform: (_ pathIndex: Int, _ ink: VectorInk) -> (fill: VectorPaint, stroke: VectorPaint, blend: Blending_mode_code)
    ) -> VectorScene {
        var updated = view
        updated.background = background ?? view.background
        let records = zip(pathIndices, records.bodies).reduce(into: records) { records, path in
            let body = Int(path.1)
            let fill = Int(records.shapes[body].paint)
            let line = records.shapes[body].over == vector_shape.absent ? nil : Int(records.shapes[body].over)
            let stroke = line.map { Int(records.shapes[$0].paint) }
            let draw = transform(path.0, VectorInk(fillColor: records.paints[fill].tint, strokeColor: stroke.map { records.paints[$0].tint } ?? .zero))
            records.paints[fill] = draw.fill
            records.shapes[body].blend_mode = UInt16(draw.blend.rawValue)
            let clips = sequence(first: records.shapes[body].mask) { index in index == vector_shape.absent ? nil : self.records.shapes[Int(index)].mask }.dropLast().reversed()
            clips.enumerated().forEach { clip in
                let index = Int(records.shapes[Int(clip.element)].paint)
                records.paints[index] = masks(path.0, clip.offset, records.paints[index].tint.w) ?? records.paints[index]
            }
            switch (line, stroke) {
            case (let line?, let stroke?):
                records.shapes[line].blend_mode = UInt16(draw.blend.rawValue)
                records.paints[stroke] = draw.stroke
            default: ()
            }
        }
        return VectorScene(self, view: updated, records: records)
    }

    var resolveKind: vector_resolve_kind { vector_resolve_kind_of(arrangement.storage, records.paints.contains(where: \.resolvesMesh)) }

    func match(_ target: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(target.width == view.width && target.height == view.height, .matchingExtent)
        try RenderingError.require(images.allSatisfy { $0.usage.isEmpty || $0.usage.contains(.shaderRead) }, .textureUsage(.shaderRead))
        try ImageGPU.match(images, target)
    }

    func prefersRaster(_ target: any MTLTexture) -> Bool { target.usage.contains(.renderTarget) && !target.usage.contains(.shaderWrite) }

    public func makeBuffers(frameRing: FrameRing, pipelineLibrary: PipelineLibrary) async throws(RenderingError) -> VectorSceneBuffers {
        try await frameRing.vectors.prepared(for: self, library: pipelineLibrary, ring: frameRing)
    }
}

public struct VectorSceneBuffers: Sendable {
    let outlines: VectorOutlineBuffers
    fileprivate let paint: VectorPaintBuffers
    let scene: VectorScene
    let owner: FrameHistory

    var resolveBuffers: [any MTLBuffer] {
        [paint.view, paint.shapes, paint.placements, outlines.tiles, outlines.segments, paint.bins, paint.references, paint.paints, paint.stops, paint.meshPoints, paint.meshHulls, paint.areas]
    }

    public var reads: [PassResourceUsage] { resolveBuffers.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } + scene.imageReads }

    public func bindResolve(output: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) -> (tables: [any MTL4ArgumentTable], usages: [PassResourceUsage]) {
        try RenderingError.require(graph.history === owner, .sameQueue)
        try scene.match(output)
        scene.images.forEach { graph.residency.retain($0) }
        let origin = try graph.scratch.allocate(SIMD3<UInt32>.zero).binding
        let step = MemoryLayout<vector_resolve_request>.stride
        let colors = try graph.buffer(of: SIMD4<Float>.self, count: paint.requests.length > step ? output.width * output.height : 1, label: "VectorColors")
        let bound = (resolveBuffers + [colors]).map { BufferBinding.buffer($0) }
        let tail = Array(repeating: BufferBinding.address(0), count: Int(grid_origin_slot) - bound.count - 1) + [origin]
        let tables = try stride(from: 0, to: paint.requests.length, by: step).map { offset throws(RenderingError) in
            try graph.argumentTable(buffers: bound + [.buffer(paint.requests, offset: offset)] + tail, textures: [output])
        }
        return (tables: tables, usages: reads + [PassResourceUsage(resource: output, access: .write(stages: .dispatch)), PassResourceUsage(resource: colors, access: .readWrite(stages: .dispatch))])
    }

    public func distances(toPathAt position: Int, within reach: Float, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(target.width == scene.view.width && target.height == scene.view.height, .matchingExtent)
        try RenderingError.require(scene.pathIndices.indices.contains(position) && reach.isFinite && reach >= 0, .parameters)
        let shape = Int(scene.records.bodies[position])
        let extent = scene.arrangement.placements[shape].outline.extent
        let rounds = vector_distance_rounds(scene.view, outlines.totals, extent, reach)
        let height = rounds > 1 ? Int(scene.view.tileGrid.y) : target.height
        let progress = rounds > 1 ? target.width * height * MemoryLayout<vector_distance_cursor>.stride : 0
        let tiles = Int(extent.x) * Int(extent.y)
        let segments = tiles > 0 ? Int(outlines.totals.segments) : 0
        let windows = segments > 0 ? vector_segment_windows(outlines.totals) : 0
        let probing = (windows > 1 ? segments : 1) * MemoryLayout<vector_exposure_cursor>.stride
        let exposures = Pass.Transient(bytes: max(segments, 1) * MemoryLayout<vector_exposure>.stride, label: "VectorExposures")
        let occupied = Pass.Transient(bytes: max(probing, tiles * MemoryLayout<UInt32>.stride + progress), label: "VectorOccupancy")
        let request = Pass.Argument.value(vector_distance_request(shape: UInt32(shape), reach: reach))
        let placed: [Pass.Binding: Pass.Argument] = [.buffer(2): .buffer(outlines.placements), .buffer(3): .buffer(outlines.tiles), .buffer(5): request]
        let traced = placed.merging([
            .buffer(0): .buffer(paint.view), .buffer(1): .buffer(paint.shapes), .buffer(4): .buffer(outlines.segments), .buffer(6): .transient(exposures), .buffer(7): .transient(occupied)
        ]) { first, _ in first }
        func summed(down: UInt32, lines: UInt32) -> Pass {
            Pass(
                "vector_occupancy", bindings: placed.merging([.buffer(6): .transient(occupied), .buffer(7): .value(down)]) { first, _ in first }, library: .rendering,
                grid: .threads(MTLSize(width: Int(lines), height: 1, depth: 1)))
        }
        let measured = traced.merging([.texture(0): .texture(target), .buffer(8): .buffer(paint.areas)]) { first, _ in first }
        let sums: [Pass] = tiles == 0 ? [] : [summed(down: 0, lines: extent.y), summed(down: 1, lines: extent.x)]
        let edges: [Pass] = (0..<windows).map { round in
            let origin = SIMD3<UInt32>(0, windows > 1 ? round + 1 : 0, 0)
            let bindings = traced.merging([.buffer(Int(grid_origin_slot)): .value(origin)]) { _, value in value }
            return Pass("vector_exposures", bindings: bindings, library: .rendering, grid: .threads(MTLSize(width: segments, height: 1, depth: 1)))
        }
        return edges + sums
            + stride(from: 0, to: target.height, by: height).flatMap { row in
                let grid = MTLSize(width: target.width, height: min(height, target.height - row), depth: 1)
                return (0..<rounds).map { round in
                    let origin = SIMD3<UInt32>(0, UInt32(row), rounds > 1 ? round + 1 : 0)
                    let bindings = measured.merging([.buffer(Int(grid_origin_slot)): .value(origin)]) { _, value in value }
                    return Pass("vector_distance", bindings: bindings, library: .rendering, grid: .threads(grid))
                }
            }
    }
}

struct VectorOutlineBuffers: Sendable {
    fileprivate let arrangement: VectorArrangement
    fileprivate let library: PipelineLibrary
    fileprivate let tolerance: Float
    let totals: vector_totals
    let placements: any MTLBuffer
    let tiles: any MTLBuffer
    let dense: any MTLBuffer
    let segments: any MTLBuffer
}

private struct VectorPaintBuffers: Sendable {
    let view: any MTLBuffer
    let shapes: any MTLBuffer
    let placements: any MTLBuffer
    let paints: any MTLBuffer
    let stops: any MTLBuffer
    let meshPoints: any MTLBuffer
    let meshHulls: any MTLBuffer
    let bins: any MTLBuffer
    let references: any MTLBuffer
    let areas: any MTLBuffer
    let requests: any MTLBuffer
}

actor VectorPreparation {
    private struct Key: Hashable {
        let scene: ObjectIdentifier
        let library: ObjectIdentifier
    }

    private let device: any MTLDevice
    private var last: VectorSceneBuffers?
    private var pending: [Key: Task<Result<VectorSceneBuffers, RenderingError>, Never>] = [:]
    private var outlines: VectorOutlineBuffers?

    init(device: any MTLDevice) { self.device = device }

    func prepared(for scene: VectorScene, library: PipelineLibrary, ring: FrameRing) async throws(RenderingError) -> VectorSceneBuffers {
        let key = Key(scene: ObjectIdentifier(scene), library: ObjectIdentifier(library))
        switch last {
        case let held? where held.scene === scene && held.outlines.library === library: return held
        default:
            switch pending[key] {
            case let task?: return try await task.value.get()
            case nil:
                let task = Task {
                    let outcome = await Result { () async throws(RenderingError) -> VectorSceneBuffers in
                        let geometry = try await outlined(scene, library: library, ring: ring)
                        return VectorSceneBuffers(outlines: geometry, paint: try await painted(scene, outlines: geometry, library: library, ring: ring), scene: scene, owner: ring.history)
                    }
                    pending.removeValue(forKey: key)
                    switch outcome {
                    case .success(let ready): last = ready
                    case .failure: ()
                    }
                    return outcome
                }
                pending[key] = task
                return try await task.value.get()
            }
        }
    }

    private func outlined(_ scene: VectorScene, library: PipelineLibrary, ring: FrameRing) async throws(RenderingError) -> VectorOutlineBuffers {
        switch outlines {
        case let held? where held.arrangement === scene.arrangement && held.library === library && held.tolerance == scene.view.tolerance: return held
        default:
            let records = scene.records
            let storage = scene.arrangement.storage
            try RenderingError.require(vector_drawable(scene.view, storage) && records.contours.allSatisfy { $0.curve_count <= vector_contour_limit }, .parameters)
            func pipeline(_ name: String) async throws(RenderingError) -> any MTLComputePipelineState { try await library.pipeline(for: ComputeRequest(name)) }
            let shapes = try device.buffer(copying: records.shapes.span, label: "VectorShapes")
            let placements = try device.buffer(copying: scene.arrangement.placements.span, label: "VectorPlacements")
            let curves = try device.buffer(copying: records.curves.span, label: "VectorCurves")
            let contours = try device.buffer(copying: records.contours.span, label: "VectorContours")
            let strokes = try device.buffer(copying: records.strokes.span, label: "VectorStrokes")
            let stations = try device.buffer(of: vector_station.self, count: max(records.curves.count, 1), label: "VectorStations")
            let tiles = try device.buffer(of: vector_tile.self, count: Int(storage.tiles) + 1, label: "VectorTiles")
            let dense = try device.buffer(of: vector_tile_reference.self, count: Int(storage.tiles) + 1, label: "VectorDenseTiles")
            let totals = try device.buffer(of: vector_totals.self, count: 1, options: .storageModeShared, label: "VectorTotals")
            let dashes = try device.buffer(copying: records.dashes.span, label: "VectorDashes")
            let widths = try device.buffer(copying: records.widths.span, label: "VectorWidths")
            let uncounted = try device.buffer(of: vector_segment.self, count: 1, label: "VectorUncountedSegments")

            func placed(_ arcs: any MTLBuffer, count: Int, into segments: any MTLBuffer, capacity: UInt32) async throws(RenderingError) -> Pass {
                var view = scene.view
                view.segment_capacity = capacity
                return Pass(
                    pipeline: try await pipeline("vector_segments"),
                    bindings: [
                        .buffer(0): .buffer(try device.buffer(copying: view, label: "VectorView")), .buffer(2): .buffer(placements), .buffer(3): .buffer(tiles), .buffer(4): .buffer(segments),
                        .buffer(5): .buffer(arcs), .buffer(6): .buffer(totals)
                    ], grid: .threads(MTLSize(width: count, height: 1, depth: 1)))
            }

            func rows(_ name: String, _ bindings: [Pass.Binding: Pass.Argument], count: Int) async throws(RenderingError) -> Pass {
                Pass(pipeline: try await pipeline(name), bindings: bindings, grid: .cooperative(MTLSize(width: count, height: 1, depth: 1), simdgroups: 1))
            }

            func ran(_ passes: [Pass], _ label: String) async throws(RenderingError) {
                let submission = try await ring.submit(label: label) { graph throws(RenderingError) in try graph.encode(passes) }
                _ = try await ring.awaitCompletion(submission)
            }

            func traced(capacity: UInt32, measured: Bool) async throws(RenderingError) -> (arcs: any MTLBuffer, totals: vector_totals) {
                let arcs = try device.buffer(of: vector_arc.self, count: Int(capacity), label: "VectorArcs")
                let cleared = [Pass.fill(tiles, range: 0..<tiles.length, value: 0), Pass.fill(totals, range: 0..<totals.length, value: 0)]
                let measuring =
                    measured ? [] : [try await rows("vector_measure", [.buffer(0): .buffer(contours), .buffer(1): .buffer(curves), .buffer(2): .buffer(stations)], count: records.contours.count)]
                let drawing = Pass(
                    pipeline: try await pipeline("vector_arcs"),
                    bindings: [
                        .buffer(0): .buffer(try device.buffer(copying: scene.view, label: "VectorView")), .buffer(1): .buffer(shapes), .buffer(2): .buffer(placements), .buffer(3): .buffer(totals),
                        .buffer(4): .buffer(arcs), .buffer(5): .buffer(curves), .buffer(6): .buffer(contours), .buffer(7): .buffer(stations), .buffer(8): .buffer(strokes), .buffer(9): .buffer(dashes),
                        .buffer(10): .buffer(widths), .buffer(11): .value(capacity)
                    ], grid: .threads(MTLSize(width: Int(storage.curves), height: Int(storage.dash_slices), depth: 1)))
                let counting =
                    storage.curves == 0
                    ? cleared
                    : cleared + measuring + [
                        drawing, try await placed(arcs, count: Int(capacity), into: uncounted, capacity: 0),
                        try await rows(
                            "vector_tiles",
                            [.buffer(2): .buffer(placements), .buffer(3): .buffer(tiles), .buffer(4): .buffer(totals), .buffer(5): .buffer(dense), .buffer(6): .value(storage.tiles + 1)],
                            count: records.shapes.count)
                    ]
                try await ran(counting, "VectorCounts")
                let found = unsafe totals.contents().load(as: vector_totals.self)
                try RenderingError.require(found.most != vector_shape.absent, .capacity(Int(found.most), limit: Int(vector_shape.absent) - 1))
                return found.arcs > capacity ? try await traced(capacity: found.arcs, measured: true) : (arcs, found)
            }

            let (arcs, found) = try await traced(capacity: max(4 * storage.curves, 1), measured: false)
            let segments = try device.buffer(of: vector_segment.self, count: Int(max(found.segments, 1)), label: "VectorSegments")
            try await ran(found.segments == 0 ? [] : [try await placed(arcs, count: Int(found.arcs), into: segments, capacity: found.segments)], "VectorSegments")
            let result = VectorOutlineBuffers(
                arrangement: scene.arrangement, library: library, tolerance: scene.view.tolerance, totals: found, placements: placements, tiles: tiles, dense: dense, segments: segments)
            outlines = result
            return result
        }
    }

    private func painted(_ scene: VectorScene, outlines: VectorOutlineBuffers, library: PipelineLibrary, ring: FrameRing) async throws(RenderingError) -> VectorPaintBuffers {
        let grid = scene.view.tileGrid
        let pipeline = try await library.pipeline(for: ComputeRequest("vector_tile_bins"))
        var view = scene.view
        view.segment_capacity = max(outlines.totals.segments, 1)
        var tables = VectorPaintTables(
            stopCapacity: min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<vector_ramp_stop>.stride),
            pointCapacity: min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<vector_mesh_point>.stride))
        let paints = try scene.records.paints.map { paint throws(RenderingError) in try paint.record(into: &tables) }
        let (stops, points) = (max(tables.stops.count, 1), max(tables.meshPoints.count, 1))
        let kind = scene.resolveKind
        let resolves = vector_resolve_passes(kind, scene.arrangement.deepest)
        let requests = (0..<resolves).map { vector_resolve_at(kind, resolves, $0) }
        let texels = Int(view.tile_size) * Int(view.tile_size)
        let footprint = Int(vector_sample_rows) * Int(vector_sample_columns) * MemoryLayout<Int32>.stride
        let layered = scene.arrangement.storage.mask_depth > vector_mask_window || paints.contains { $0.kind == .mesh && vector_mesh_rounds($0.count, $0.columns) > 0 }
        var placements = layered ? scene.arrangement.placements : []
        let coverage =
            layered
            ? placements.withUnsafeMutableBufferPointer { placed in
                scene.records.shapes.withUnsafeBufferPointer { shapes in
                    paints.withUnsafeBufferPointer { colors in unsafe vector_layer_planes(view, shapes.baseAddress, colors.baseAddress, placed.baseAddress, outlines.totals.coverage) }
                }
            } : outlines.totals.coverage
        let planes = max(Int(coverage) * MemoryLayout<UInt32>.stride, Int(outlines.totals.checkpoints) * footprint)
        try RenderingError.require(planes <= device.maxBufferLength / texels, .capacity(planes, limit: device.maxBufferLength / texels))
        let buffers = VectorPaintBuffers(
            view: try device.buffer(copying: view, label: "VectorView"), shapes: try device.buffer(copying: scene.records.shapes.span, label: "VectorShapes"),
            placements: coverage == outlines.totals.coverage ? outlines.placements : try device.buffer(copying: placements.span, label: "VectorLayerPlacements"),
            paints: try device.buffer(copying: paints.span, label: "VectorPaints"), stops: try device.buffer(of: vector_ramp_stop.self, count: stops, label: "VectorStops"),
            meshPoints: try device.buffer(of: vector_mesh_point.self, count: points, label: "VectorMeshPoints"),
            meshHulls: try device.buffer(of: SIMD4<Float>.self, count: Int(vector_hulls_a_point) * points, label: "VectorMeshHulls"),
            bins: try device.buffer(of: vector_tile_bin.self, count: Int(grid.x) * Int(grid.y), label: "VectorTileBins"),
            references: try device.buffer(of: vector_tile_reference.self, count: Int(max(scene.arrangement.storage.references, 1)), label: "VectorTileReferences"),
            areas: try device.buffer(of: UInt32.self, count: max(texels * Int(coverage), 1), label: "VectorAreas"), requests: try device.buffer(copying: requests.span, label: "VectorResolveRequests"))
        let crossing = try await library.pipeline(for: ComputeRequest("vector_tile_rows"))
        let rows = try device.buffer(of: vector_tile_row.self, count: Int(grid.y), label: "VectorTileRows")
        let rowShapes = try device.buffer(of: UInt32.self, count: Int(max(scene.arrangement.storage.row_shapes, 1)), label: "VectorRowShapes")
        let painted = Pass.Argument.buffer(buffers.paints, accesses: scene.imageReads)
        let shared: [Pass.Binding: Pass.Argument] = [
            .buffer(0): .buffer(buffers.view), .buffer(1): .buffer(buffers.shapes), .buffer(2): .buffer(outlines.placements), .buffer(8): .buffer(rows), .buffer(9): .buffer(rowShapes)
        ]
        let tiled: [Pass.Binding: Pass.Argument] = [.buffer(3): .buffer(outlines.tiles), .buffer(5): .buffer(buffers.bins), .buffer(6): .buffer(buffers.references), .buffer(7): painted]
        let mixing: [Pass.Binding: Pass.Argument] = [
            .buffer(0): .buffer(buffers.view), .buffer(7): painted, .buffer(8): .buffer(try device.buffer(copying: tables.stops.span, label: "VectorStatedStops")),
            .buffer(9): .buffer(try device.buffer(copying: tables.meshPoints.span, label: "VectorStatedMeshPoints")), .buffer(10): .buffer(buffers.meshHulls), .buffer(11): .buffer(buffers.stops),
            .buffer(12): .buffer(buffers.meshPoints)
        ]
        let colors = tables.stops.isEmpty && tables.meshPoints.isEmpty ? nil : try await library.pipeline(for: ComputeRequest("vector_paint_colors"))
        let mixed: [Pass] =
            colors.map { pipeline in
                let start = Pass(pipeline: pipeline, bindings: mixing, grid: .threads(MTLSize(width: paints.count, height: 1, depth: 1)))
                return [start]
                    + paints.indices.flatMap { index in
                        (0..<vector_ramp_continuations(paints[index])).map { part in
                            let origin = SIMD3<UInt32>(UInt32(index), part + 1, 0)
                            let bindings = mixing.merging([.buffer(Int(grid_origin_slot)): .value(origin)]) { _, position in position }
                            return Pass(pipeline: pipeline, bindings: bindings, grid: .threads(MTLSize(width: 1, height: 1, depth: 1)))
                        }
                    }
            } ?? []
        let rounds = vector_dense_rounds(outlines.totals)
        let covering = rounds == 0 ? nil : try await library.pipeline(for: ComputeRequest("vector_dense_areas"))
        let cursors = placements.lazy.map { vector_mask_scratch(view, $0) }.max() ?? 0
        let checkpoints = Pass.Transient(bytes: max(texels * Int(outlines.totals.checkpoints) * footprint, cursors, MemoryLayout<Int32>.stride), label: "VectorCoverageChunks")
        let covered: [Pass] =
            covering.map { pipeline in
                (0..<rounds).map { round in
                    let request = vector_dense_at(outlines.totals, scene.arrangement.storage.tiles + 1, round)
                    let work = vector_dense_grid(view, outlines.totals, request)
                    return Pass(
                        pipeline: pipeline,
                        bindings: [
                            .buffer(0): .buffer(buffers.view), .buffer(1): .buffer(buffers.shapes), .buffer(2): .buffer(outlines.placements), .buffer(3): .buffer(outlines.tiles),
                            .buffer(4): .buffer(outlines.segments), .buffer(5): .buffer(outlines.dense), .buffer(6): .buffer(buffers.areas), .buffer(7): .transient(checkpoints),
                            .buffer(8): .value(request)
                        ], grid: .threads(MTLSize(width: Int(work.x), height: Int(work.y), depth: Int(work.z))))
                }
            } ?? []
        func layers(_ stage: any MTLComputePipelineState, shading: Bool) -> [Pass] {
            let common: [Pass.Binding: Pass.Argument] = [
                .buffer(0): .buffer(buffers.view), .buffer(1): .buffer(buffers.shapes), .buffer(2): .buffer(buffers.placements), .buffer(3): .buffer(outlines.tiles),
                .buffer(7): shading ? .buffer(buffers.paints) : painted, .buffer(9): .buffer(buffers.meshPoints), .buffer(10): .buffer(buffers.meshHulls), .buffer(11): .buffer(buffers.areas)
            ]
            let clipped: [Pass.Binding: Pass.Argument] = [.buffer(4): .buffer(outlines.segments), .buffer(5): .transient(checkpoints), .buffer(8): .buffer(buffers.stops)]
            let inputs = shading ? common : common.merging(clipped) { first, _ in first }
            return placements.indices.flatMap { index in
                let placement = placements[index]
                return (0..<vector_layer_passes(view, placement, shading)).map { step in
                    let request = vector_layer_at(view, placement, shading, UInt32(index), step)
                    let extent = MTLSize(width: Int(request.extent.x), height: Int(request.extent.y), depth: 1)
                    let bindings = inputs.merging([.buffer(6): .value(request)]) { _, value in value }
                    return Pass(pipeline: stage, bindings: bindings, grid: .threads(extent))
                }
            }
        }
        let shaded = placements.contains { $0.mesh.rounds > 0 } ? layers(try await library.pipeline(for: ComputeRequest("vector_mesh_colors")), shading: true) : []
        let clipped = placements.contains { $0.masks.rounds > 0 } ? layers(try await library.pipeline(for: ComputeRequest("vector_layer_masks")), shading: false) : []
        let prepared = mixed + covered + shaded + clipped
        let passes: [Pass] =
            prepared + [
                Pass(pipeline: crossing, bindings: shared, grid: .cooperative(MTLSize(width: Int(grid.y), height: 1, depth: 1), simdgroups: 1)),
                Pass(
                    pipeline: pipeline, bindings: shared.merging(tiled) { first, _ in first },
                    grid: .cooperative(MTLSize(width: 1 + (Int(grid.x) - 1) / pipeline.threadExecutionWidth, height: Int(grid.y), depth: 1), simdgroups: 1))
            ]
        let submission = try await ring.submit(label: "VectorTileBins") { graph throws(RenderingError) in try graph.encode(passes) }
        _ = try await ring.awaitCompletion(submission)
        return buffers
    }
}
