internal import Algorithms
internal import Containers
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ShadingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct VectorPaint: Sendable {
    @MemberwiseInit(.public) public struct Gradient: Sendable {
        public var stops: [VectorGradientStop]
        public var across: TextureWrapMode = .clamp
        public var interpolation: VectorInterpolation = .oklab
    }

    public enum Style: Sendable {
        case solid
        case linear(Gradient)
        case radial(Gradient, focus: SIMD2<Float> = .zero, focusRadius: Float = 0)
        case conic(Gradient, sweep: Float = 1)
        case mesh(points: [VectorMeshPoint], columns: Int, smoothness: Float = 0, interpolation: VectorInterpolation = .oklab)
        case image(any MTLTexture, across: TextureWrapMode = .transparentBlack, down: TextureWrapMode = .transparentBlack)
    }

    public let tint: SIMD4<Float>
    public let style: Style
    public let frame: PackedFloat3x2

    public var image: (any MTLTexture)? {
        switch style {
        case .image(let texture, _, _): texture
        case .solid, .linear, .radial, .conic, .mesh: nil
        }
    }

    public init(_ style: Style, tint: SIMD4<Float> = .one, frame: PackedFloat3x2 = .init(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero))) {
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

    fileprivate func record(into tables: inout VectorPaintTables) -> VectorPaintRecord {
        var record = VectorPaintRecord(
            image: .init(), frame: frame, tint: tint, focus: .zero, focusRadius: 0, sweep: 1, smoothness: 0, first: 0, count: 0, columns: 0, across: .transparentBlack, down: .transparentBlack,
            kind: .solid, interpolation: .oklab, reserved: 0)
        func ramp(_ gradient: Gradient, _ kind: VectorPaintKind) {
            (record.kind, record.first, record.count) = (kind, UInt32(tables.stops.count), UInt32(gradient.stops.count))
            (record.across, record.interpolation) = (gradient.across, gradient.interpolation)
            tables.stops += gradient.stops
        }
        switch style {
        case .solid: ()
        case .linear(let gradient): ramp(gradient, .linear)
        case .radial(let gradient, let focus, let focusRadius):
            ramp(gradient, .radial)
            (record.focus, record.focusRadius) = (focus, focusRadius)
        case .conic(let gradient, let sweep):
            ramp(gradient, .conic)
            record.sweep = min(max(sweep, 0x1p-20), 1)
        case .mesh(let points, let columns, let smoothness, let interpolation):
            (record.kind, record.first, record.count, record.columns) = (.mesh, UInt32(tables.meshPoints.count), UInt32(points.count), UInt32(max(columns, 0)))
            (record.smoothness, record.interpolation) = (smoothness, interpolation)
            tables.meshPoints += points
        case .image(_, let across, let down): (record.kind, record.across, record.down) = (.image, across, down)
        }
        return ImageGPU.attach(record, [(\.image, image)])
    }

    fileprivate var isMesh: Bool {
        switch style {
        case .mesh: true
        case .solid, .linear, .radial, .conic, .image: false
        }
    }

    fileprivate var isDrawable: Bool {
        switch style {
        case .solid, .image: true
        case .linear(let gradient), .radial(let gradient, _, _), .conic(let gradient, _):
            gradient.stops.count <= Int(vector_stop_limit) && zip(gradient.stops, gradient.stops.dropFirst()).allSatisfy { one, next in one.position <= next.position }
        case .mesh(let points, let columns, _, _): columns > 1 && points.count.isMultiple(of: columns) && (columns - 1) * max(points.count / columns - 1, 0) <= Int(vector_patch_limit)
        }
    }
}

private struct VectorPaintTables {
    var stops: [VectorGradientStop] = []
    var meshPoints: [VectorMeshPoint] = []
}

public struct VectorInk: Sendable {
    public let fillColor: SIMD4<Float>
    public let strokeColor: SIMD4<Float>
}

public struct VectorCoverage: Sendable {
    public let tolerance: Float

    public init(tolerance: Float = 0x1p-9) { self.tolerance = max(1 / Float(VectorView.pixelSteps), tolerance) }
}

extension VectorShape { static let absent = UInt32(absentIndex) }

struct VectorRecords: Sendable {
    var curves: [VectorCurve] = []
    var contours: [VectorContour] = []
    var strokes: [VectorStroke] = []
    var shapes: [VectorShape] = []
    var paints: [VectorPaint] = []
    var dashes: [Float] = []
    var widths: [VectorWidth] = []
    var bodies: [UInt32] = []

    mutating func append(points: [SIMD2<Float>], contours spans: [(count: UInt32, closed: Bool)]) -> UInt32 {
        let first = UInt32(curves.count)
        contours += spans.reductions(VectorContour(firstCurve: first, curveCount: 0, closed: 0, length: 0)) { previous, span in
            VectorContour(firstCurve: previous.firstCurve + previous.curveCount, curveCount: span.count, closed: span.closed ? 1 : 0, length: 0)
        }.dropFirst()
        curves += points.chunks(ofCount: 4).map { VectorCurve(start: $0[$0.startIndex], startControl: $0[$0.startIndex + 1], endControl: $0[$0.startIndex + 2], end: $0[$0.startIndex + 3]) }
        return first
    }

    mutating func append(_ style: VectorStrokeStyle, width: Float) -> UInt32 {
        let pattern = style.dashes.count.isMultiple(of: 2) ? style.dashes : style.dashes + style.dashes
        let stroke = VectorStroke(
            width: width, offset: style.offset, miterLimit: style.miterLimit, startTaper: style.startTaper, endTaper: style.endTaper, bristleWidth: style.bristleWidth,
            bristleLength: style.bristleLength, dashPhase: style.dashPhase, firstDash: UInt32(dashes.count), dashCount: UInt32(pattern.count), firstWidth: UInt32(widths.count),
            widthCount: UInt32(style.widths.count), startCap: style.startCap, endCap: style.endCap, join: style.join, space: style.space)
        dashes += pattern
        widths += style.widths.sorted { one, other in one.position < other.position }.map { VectorWidth(position: $0.position, left: $0.left, right: $0.right) }
        return Self.push(stroke, onto: &strokes)
    }

    mutating func append(_ shape: VectorShape) -> UInt32 { Self.push(shape, onto: &shapes) }

    mutating func append(_ paint: VectorPaint) -> UInt32 { Self.push(paint, onto: &paints) }

    private static func push<Element>(_ element: Element, onto elements: inout [Element]) -> UInt32 {
        elements.append(element)
        return UInt32(elements.count - 1)
    }
}

private final class VectorArrangement: Sendable {
    let placements: [VectorPlacement]
    let storage: VectorStorage
    let deepest: UInt32

    init(view: VectorView, records: VectorRecords) {
        var storage = VectorStorage()
        let placements = unsafe [VectorPlacement](unsafeUninitializedCapacity: records.shapes.count) { buffer, count in
            records.shapes.withUnsafeBufferPointer { shapes in
                records.strokes.withUnsafeBufferPointer { strokes in
                    records.dashes.withUnsafeBufferPointer { dashes in
                        storage = shapes.indices.reduce(VectorStorage()) { before, index in
                            unsafe vector_arranged(view, shapes.baseAddress, strokes.baseAddress, dashes.baseAddress, buffer.baseAddress, before, UInt32(index))
                        }
                    }
                }
            }
            count = records.shapes.count
        }
        let grid = view.tileGrid
        var changes = [UInt32](repeating: 0, count: (Int(grid.x) + 1) * (Int(grid.y) + 1))
        deepest = changes.withUnsafeMutableBufferPointer { changes in
            records.shapes.withUnsafeBufferPointer { shapes in
                placements.withUnsafeBufferPointer { placed in unsafe vector_deepest_tile(view, shapes.baseAddress, placed.baseAddress, changes.baseAddress) }
            }
        }
        self.placements = placements
        self.storage = storage
    }
}

public final class VectorScene: Sendable {
    public let view: VectorView
    public let pathIndices: [Int]
    public let deduplicatedGeometryCount: Int
    let records: VectorRecords
    fileprivate let arrangement: VectorArrangement

    public var shapes: [VectorShape] { records.shapes }
    public var curves: [VectorCurve] { records.curves }
    var images: [any MTLTexture] { Array(records.paints.compactMap(\.image).uniqued(on: { ObjectIdentifier($0) })) }
    var imageReads: [PassResourceUsage] { images.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } }

    init(view: VectorView, records: VectorRecords, pathIndices: [Int], uniqueCount: Int) {
        self.view = view
        self.records = records
        self.pathIndices = pathIndices
        deduplicatedGeometryCount = uniqueCount
        arrangement = VectorArrangement(view: view, records: records)
    }

    private init(_ scene: VectorScene, view: VectorView, records: VectorRecords) {
        self.view = view
        self.records = records
        pathIndices = scene.pathIndices
        deduplicatedGeometryCount = scene.deduplicatedGeometryCount
        arrangement = scene.arrangement
    }

    public func path(at position: Int) -> VectorShape { records.shapes[Int(records.bodies[position])] }

    public func withCoverage(_ coverage: VectorCoverage) -> VectorScene {
        var updated = view
        updated.tolerance = coverage.tolerance
        return VectorScene(view: updated, records: records, pathIndices: pathIndices, uniqueCount: deduplicatedGeometryCount)
    }

    public func painted(background: SIMD4<Float>? = nil, _ transform: (_ pathIndex: Int, _ ink: VectorInk) -> (fill: VectorPaint, stroke: VectorPaint, blend: ShaderBlendMode)) -> VectorScene {
        var updated = view
        updated.background = background ?? view.background
        let records = zip(pathIndices, records.bodies).reduce(into: records) { records, path in
            let body = Int(path.1)
            let fill = Int(records.shapes[body].paint)
            let line = records.shapes[body].over == VectorShape.absent ? nil : Int(records.shapes[body].over)
            let stroke = line.map { Int(records.shapes[$0].paint) }
            let draw = transform(path.0, VectorInk(fillColor: records.paints[fill].tint, strokeColor: stroke.map { records.paints[$0].tint } ?? .zero))
            records.paints[fill] = draw.fill
            records.shapes[body].blendMode = UInt16(draw.blend.rawValue)
            switch (line, stroke) {
            case (let line?, let stroke?):
                records.shapes[line].blendMode = UInt16(draw.blend.rawValue)
                records.paints[stroke] = draw.stroke
            default: ()
            }
        }
        return VectorScene(self, view: updated, records: records)
    }

    var resolveKind: VectorResolveKind { vector_resolve_kind_of(arrangement.storage, records.paints.contains(where: \.isMesh)) }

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
        [paint.view, paint.shapes, outlines.placements, outlines.tiles, outlines.segments, paint.bins, paint.references, paint.paints, paint.stops, paint.meshPoints, paint.meshHulls, paint.areas]
    }

    public var reads: [PassResourceUsage] {
        resolveBuffers.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } + scene.imageReads
    }

    public var colors: any MTLBuffer { paint.colors }

    public func bindResolve(output: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) -> [any MTL4ArgumentTable] {
        try RenderingError.require(graph.history === owner, .sameQueue)
        try scene.match(output)
        scene.images.forEach { graph.residency.retain($0) }
        let origin = try graph.scratch.allocate(SIMD3<UInt32>.zero).binding
        return try paint.requests.map { request throws(RenderingError) in
            let bound = (resolveBuffers + [paint.colors, request]).map { BufferBinding.buffer($0) }
            return try graph.argumentTable(buffers: bound + repeatElement(.address(0), count: Int(grid_origin_slot) - bound.count) + [origin], textures: [output])
        }
    }

    public func distances(toPathAt position: Int, within reach: Float, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(target.width == scene.view.width && target.height == scene.view.height, .matchingExtent)
        try RenderingError.require(scene.pathIndices.indices.contains(position) && reach >= 0 && reach <= Float(scene.view.tileSize * UInt32(vector_ring_limit)), .parameters)
        let shape = Int(scene.records.bodies[position])
        let extent = scene.arrangement.placements[shape].outline.extent
        let exposures = Pass.Transient(bytes: Int(outlines.totals.segments) * MemoryLayout<VectorExposure>.stride, label: "VectorExposures")
        let occupied = Pass.Transient(bytes: Int(extent.x) * Int(extent.y) * MemoryLayout<UInt32>.stride, label: "VectorOccupancy")
        let request = Pass.Argument.value(VectorDistanceRequest(shape: UInt32(shape), reach: reach))
        let placed: [Pass.Binding: Pass.Argument] = [.buffer(2): .buffer(outlines.placements), .buffer(3): .buffer(outlines.tiles), .buffer(5): request]
        let traced = placed.merging([.buffer(0): .buffer(paint.view), .buffer(1): .buffer(paint.shapes), .buffer(4): .buffer(outlines.segments), .buffer(6): .transient(exposures)]) { first, _ in first
        }
        func summed(down: UInt32, lines: UInt32) -> Pass {
            Pass(
                "vector_occupancy", bindings: placed.merging([.buffer(6): .transient(occupied), .buffer(7): .value(down)]) { first, _ in first }, library: .rendering,
                grid: .threads(MTLSize(width: Int(lines), height: 1, depth: 1)))
        }
        let measured = traced.merging([.texture(0): .texture(target), .buffer(7): .transient(occupied), .buffer(8): .buffer(paint.areas)]) { first, _ in first }
        return outlines.totals.segments == 0 || extent.x == 0 || extent.y == 0
            ? [Pass("vector_distance", bindings: measured.merging([.buffer(6): .value(VectorExposure()), .buffer(7): .value(UInt32(0))]) { _, empty in empty }, library: .rendering)]
            : [
                summed(down: 0, lines: extent.y), summed(down: 1, lines: extent.x),
                Pass("vector_exposures", bindings: traced, library: .rendering, grid: .threads(MTLSize(width: Int(outlines.totals.segments), height: 1, depth: 1))),
                Pass("vector_distance", bindings: measured, library: .rendering)
            ]
    }
}

struct VectorOutlineBuffers: Sendable {
    fileprivate let arrangement: VectorArrangement
    fileprivate let tolerance: Float
    let totals: VectorTotals
    let placements: any MTLBuffer
    let tiles: any MTLBuffer
    let dense: any MTLBuffer
    let segments: any MTLBuffer
}

private struct VectorPaintBuffers: Sendable {
    let view: any MTLBuffer
    let shapes: any MTLBuffer
    let paints: any MTLBuffer
    let stops: any MTLBuffer
    let meshPoints: any MTLBuffer
    let meshHulls: any MTLBuffer
    let bins: any MTLBuffer
    let references: any MTLBuffer
    let areas: any MTLBuffer
    let colors: any MTLBuffer
    let requests: [any MTLBuffer]
}

actor VectorPreparation {
    private let device: any MTLDevice
    private weak var lastScene: VectorScene?
    private var last: VectorSceneBuffers?
    private var outlines: VectorOutlineBuffers?

    init(device: any MTLDevice) { self.device = device }

    func prepared(for scene: VectorScene, library: PipelineLibrary, ring: FrameRing) async throws(RenderingError) -> VectorSceneBuffers {
        switch last {
        case let held? where lastScene === scene: return held
        default:
            let outlined = try await outlined(scene, library: library, ring: ring)
            let result = VectorSceneBuffers(outlines: outlined, paint: try await painted(scene, outlines: outlined, library: library, ring: ring), scene: scene, owner: ring.history)
            last = result
            lastScene = scene
            return result
        }
    }

    private func outlined(_ scene: VectorScene, library: PipelineLibrary, ring: FrameRing) async throws(RenderingError) -> VectorOutlineBuffers {
        switch outlines {
        case let held? where held.arrangement === scene.arrangement && held.tolerance == scene.view.tolerance: return held
        default:
            let records = scene.records
            let storage = scene.arrangement.storage
            try RenderingError.require(vector_drawable(scene.view, storage) && records.contours.allSatisfy { $0.curveCount <= vector_contour_limit }, .parameters)
            func pipeline(_ name: String) async throws(RenderingError) -> any MTLComputePipelineState { try await library.pipeline(for: ComputeRequest(name)) }
            let shapes = try device.buffer(copying: records.shapes.span, label: "VectorShapes")
            let placements = try device.buffer(copying: scene.arrangement.placements.span, label: "VectorPlacements")
            let curves = try device.buffer(copying: records.curves.span, label: "VectorCurves")
            let contours = try device.buffer(copying: records.contours.span, label: "VectorContours")
            let strokes = try device.buffer(copying: records.strokes.span, label: "VectorStrokes")
            let stations = try device.buffer(of: VectorStation.self, count: max(records.curves.count, 1), label: "VectorStations")
            let tiles = try device.buffer(of: VectorTile.self, count: Int(storage.tiles) + 1, label: "VectorTiles")
            let dense = try device.buffer(of: VectorTileReference.self, count: Int(storage.tiles) + 1, label: "VectorDenseTiles")
            let totals = try device.buffer(of: VectorTotals.self, count: 1, options: .storageModeShared, label: "VectorTotals")
            let dashes = try device.buffer(copying: records.dashes.span, label: "VectorDashes")
            let widths = try device.buffer(copying: records.widths.span, label: "VectorWidths")
            let uncounted = try device.buffer(of: VectorTileSegment.self, count: 1, label: "VectorUncountedSegments")

            func placed(_ arcs: any MTLBuffer, count: Int, into segments: any MTLBuffer, capacity: UInt32) async throws(RenderingError) -> Pass {
                var view = scene.view
                view.segmentCapacity = capacity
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

            func traced(capacity: UInt32, measured: Bool) async throws(RenderingError) -> (arcs: any MTLBuffer, totals: VectorTotals) {
                let arcs = try device.buffer(of: VectorArc.self, count: Int(capacity), label: "VectorArcs")
                let cleared = [Pass.fill(tiles, range: 0..<tiles.length, value: 0), Pass.fill(totals, range: 0..<totals.length, value: 0)]
                let measuring =
                    measured ? [] : [try await rows("vector_measure", [.buffer(0): .buffer(contours), .buffer(1): .buffer(curves), .buffer(2): .buffer(stations)], count: records.contours.count)]
                let drawing = Pass(
                    pipeline: try await pipeline("vector_arcs"),
                    bindings: [
                        .buffer(0): .buffer(try device.buffer(copying: scene.view, label: "VectorView")), .buffer(1): .buffer(shapes), .buffer(2): .buffer(placements), .buffer(3): .buffer(totals),
                        .buffer(4): .buffer(arcs), .buffer(5): .buffer(curves), .buffer(6): .buffer(contours), .buffer(7): .buffer(stations), .buffer(8): .buffer(strokes), .buffer(9): .buffer(dashes),
                        .buffer(10): .buffer(widths), .buffer(11): .value(capacity)
                    ], grid: .threads(MTLSize(width: Int(storage.curves), height: Int(storage.dashSlices), depth: 1)))
                let counting =
                    storage.curves == 0
                    ? cleared
                    : cleared + measuring + [
                        drawing, try await placed(arcs, count: Int(capacity), into: uncounted, capacity: 0),
                        try await rows(
                            "vector_tiles", [.buffer(2): .buffer(placements), .buffer(3): .buffer(tiles), .buffer(4): .buffer(totals), .buffer(5): .buffer(dense)], count: records.shapes.count)
                    ]
                try await ran(counting, "VectorCounts")
                let found = unsafe totals.contents().load(as: VectorTotals.self)
                return found.arcs > capacity ? try await traced(capacity: found.arcs, measured: true) : (arcs, found)
            }

            let (arcs, found) = try await traced(capacity: max(4 * storage.curves, 1), measured: false)
            let segments = try device.buffer(of: VectorTileSegment.self, count: Int(max(found.segments, 1)), label: "VectorSegments")
            try await ran(found.segments == 0 ? [] : [try await placed(arcs, count: Int(found.arcs), into: segments, capacity: found.segments)], "VectorSegments")
            let result = VectorOutlineBuffers(arrangement: scene.arrangement, tolerance: scene.view.tolerance, totals: found, placements: placements, tiles: tiles, dense: dense, segments: segments)
            outlines = result
            return result
        }
    }

    private func painted(_ scene: VectorScene, outlines: VectorOutlineBuffers, library: PipelineLibrary, ring: FrameRing) async throws(RenderingError) -> VectorPaintBuffers {
        let grid = scene.view.tileGrid
        let pipeline = try await library.pipeline(for: ComputeRequest("vector_tile_bins"))
        var view = scene.view
        view.segmentCapacity = max(outlines.totals.segments, 1)
        try RenderingError.require(scene.records.paints.allSatisfy(\.isDrawable), .parameters)
        let (paints, tables) = scene.records.paints.reduce(into: ([VectorPaintRecord](), VectorPaintTables())) { held, paint in held.0.append(paint.record(into: &held.1)) }
        let (stops, points) = (max(tables.stops.count, 1), max(tables.meshPoints.count, 1))
        let layers = vector_resolve_layers(scene.resolveKind)
        let resolves = max(1, (scene.arrangement.deepest + layers - 1) / layers)
        let texels = Int(view.tileSize * view.tileSize)
        let buffers = VectorPaintBuffers(
            view: try device.buffer(copying: view, label: "VectorView"), shapes: try device.buffer(copying: scene.records.shapes.span, label: "VectorShapes"),
            paints: try device.buffer(copying: paints.span, label: "VectorPaints"), stops: try device.buffer(of: VectorRampStop.self, count: stops, label: "VectorStops"),
            meshPoints: try device.buffer(of: VectorMeshPoint.self, count: points, label: "VectorMeshPoints"),
            meshHulls: try device.buffer(of: SIMD4<Float>.self, count: Int(vector_hulls_a_point) * points, label: "VectorMeshHulls"),
            bins: try device.buffer(of: VectorTileBin.self, count: Int(grid.x) * Int(grid.y), label: "VectorTileBins"),
            references: try device.buffer(of: VectorTileReference.self, count: Int(max(scene.arrangement.storage.references, 1)), label: "VectorTileReferences"),
            areas: try device.buffer(of: Float.self, count: max(texels * Int(outlines.totals.dense), 1), label: "VectorAreas"),
            colors: try device.buffer(of: SIMD4<Float>.self, count: resolves > 1 ? Int(view.width) * Int(view.height) : 1, label: "VectorColors"),
            requests: try (0..<resolves).map { pass throws(RenderingError) in
                try device.buffer(copying: VectorResolveRequest(first: pass * layers, last: pass + 1 == resolves ? 1 : 0), label: "VectorResolveRequest")
            })
        let crossing = try await library.pipeline(for: ComputeRequest("vector_tile_rows"))
        let rows = try device.buffer(of: VectorTileRow.self, count: Int(grid.y), label: "VectorTileRows")
        let rowShapes = try device.buffer(of: UInt32.self, count: Int(max(scene.arrangement.storage.rowShapes, 1)), label: "VectorRowShapes")
        let painted = Pass.Argument.buffer(buffers.paints, accesses: scene.imageReads)
        let shared: [Pass.Binding: Pass.Argument] = [
            .buffer(0): .buffer(buffers.view), .buffer(1): .buffer(buffers.shapes), .buffer(2): .buffer(outlines.placements), .buffer(8): .buffer(rows), .buffer(9): .buffer(rowShapes)
        ]
        let tiled: [Pass.Binding: Pass.Argument] = [
            .buffer(3): .buffer(outlines.tiles), .buffer(5): .buffer(buffers.bins), .buffer(6): .buffer(buffers.references), .buffer(7): painted
        ]
        let mixing: [Pass.Binding: Pass.Argument] = [
            .buffer(0): .buffer(buffers.view), .buffer(7): painted, .buffer(8): .buffer(try device.buffer(copying: tables.stops.span, label: "VectorStatedStops")),
            .buffer(9): .buffer(try device.buffer(copying: tables.meshPoints.span, label: "VectorStatedMeshPoints")), .buffer(10): .buffer(buffers.meshHulls), .buffer(11): .buffer(buffers.stops),
            .buffer(12): .buffer(buffers.meshPoints)
        ]
        let mixed =
            tables.stops.isEmpty && tables.meshPoints.isEmpty
            ? [] : [Pass(pipeline: try await library.pipeline(for: ComputeRequest("vector_paint_colors")), bindings: mixing, grid: .threads(MTLSize(width: paints.count, height: 1, depth: 1)))]
        let covering = outlines.totals.dense == 0 ? nil : try await library.pipeline(for: ComputeRequest("vector_dense_areas"))
        let rounds = (outlines.totals.most + UInt32(vector_dense_segments) - 1) / UInt32(vector_dense_segments)
        let covered =
            covering.map { pipeline in
                (0..<rounds).map { round in
                    Pass(
                        pipeline: pipeline,
                        bindings: [
                            .buffer(0): .buffer(buffers.view), .buffer(1): .buffer(buffers.shapes), .buffer(2): .buffer(outlines.placements), .buffer(3): .buffer(outlines.tiles),
                            .buffer(4): .buffer(outlines.segments), .buffer(5): .buffer(outlines.dense), .buffer(6): .buffer(buffers.areas), .buffer(7): .value(round)
                        ], grid: .threads(MTLSize(width: texels, height: Int(outlines.totals.dense), depth: 1)))
                }
            } ?? []
        let passes =
            mixed + covered + [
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
