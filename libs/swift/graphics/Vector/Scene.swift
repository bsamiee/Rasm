internal import Algorithms
internal import Dispatch
internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import Synchronization
public import VectorLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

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
        contours += spans.reductions(vector_contour(first_curve: first, curve_count: 0, closed: 0)) { previous, span in
            vector_contour(first_curve: previous.first_curve + previous.curve_count, curve_count: span.count, closed: span.closed ? 1 : 0)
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

final class VectorArrangement: Sendable {
    let spans: [vector_span]
    let placements: [vector_placement]
    let placedSpans: [vector_span]
    let storage: vector_storage
    let mostPieces: UInt32
    let deepest: UInt32
    let outlines = LatestResult<VectorOutlines.Key, VectorOutlines>()

    init(view: vector_view, records: VectorRecords) {
        let (curves, contours) = (UInt32(records.curves.count), UInt32(records.contours.count))
        let spans = unsafe [vector_span](unsafeUninitializedCapacity: records.curves.count) { buffer, count in
            unsafe vector_paths_measure(records.curves, curves, records.contours, contours, 0, matrix_identity_float3x3, buffer.baseAddress)
            count = records.curves.count
        }
        var storage = vector_storage()
        let placements = unsafe [vector_placement](unsafeUninitializedCapacity: records.shapes.count) { buffer, count in
            records.shapes.withUnsafeBufferPointer { shapes in
                records.strokes.withUnsafeBufferPointer { strokes in
                    storage = shapes.indices.reduce(vector_storage()) { before, index in
                        unsafe vector_arranged(view, shapes.baseAddress, strokes.baseAddress, buffer.baseAddress, before, UInt32(index))
                    }
                }
            }
            count = records.shapes.count
        }
        let isDrawable = vector_drawable(view, storage)
        var mostPieces: UInt32 = 0
        placedSpans =
            isDrawable
            ? unsafe [vector_span](unsafeUninitializedCapacity: Int(storage.spans)) { buffer, count in
                mostPieces = unsafe vector_placed_measure(
                    view, records.shapes, records.strokes, records.dashes, placements, records.curves, curves, records.contours, contours, spans, buffer.baseAddress)
                count = Int(storage.spans)
            } : []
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
            case _ where !isDrawable: 0
            case _ where visible.dropFirst().isEmpty: 1
            default: depth()
            }
        self.spans = spans
        self.placements = placements
        self.storage = storage
        self.mostPieces = mostPieces
    }
}

private struct Outline: Hashable, Sendable {
    struct Contour: Hashable { var count: UInt32, closed: Bool }

    let extent: SIMD2<Float>
    let points: [SIMD2<Float>]
    let contours: [Contour]
}

private struct PreparedGeometry: Sendable {
    let origin: SIMD2<Float>
    let outline: Outline
}

extension PreparedGeometry {
    init?(_ subpaths: [VectorSubpath], configuration: VectorScene.Configuration, dots: Bool = false) {
        let curves = subpaths.flatMap { subpath in
            let finite = subpath.closedSegments.map(\.controls).filter { $0.allSatisfy(\.isFinite) }
            let extended = finite.filter { curve in curve.dropFirst().contains { simd_distance_squared($0, curve[0]) > configuration.degenerateDistanceSquared } }
            let present = extended.isEmpty && dots ? finite.prefix(1).map { Array(repeating: $0[0], count: $0.count) } : extended
            return present.chunked { previous, next in previous[3] == next[0] }.map { chunk in
                (points: chunk.flatMap(\.self), contour: Outline.Contour(count: UInt32(chunk.count), closed: subpath.closed && chunk.first?[0] == chunk.last?[3]))
            }
        }
        let points = curves.flatMap(\.points)
        let low = points.reduce(SIMD2(repeating: .infinity), simd_min)
        let extent = points.reduce(SIMD2(repeating: -.infinity), simd_max) - low
        switch UInt32(exactly: points.count) {
        case let count? where count > 0 && low.isFinite && extent.isFinite: self.init(origin: low, outline: Outline(extent: extent, points: points.map { $0 - low }, contours: curves.map(\.contour)))
        default: return nil
        }
    }
}

private struct PreparedPath: Sendable {
    let index: Int
    let path: VectorPath
    let geometry: PreparedGeometry
    let clips: [PreparedGeometry?]

    static func prepared(_ paths: [VectorPath], configuration: VectorScene.Configuration) -> [Self] {
        let threads = paths.count < configuration.parallelPathThreshold ? 1 : ProcessInfo.processInfo.activeProcessorCount
        let batches = Array(paths.chunks(ofCount: 1 + max(paths.count - 1, 0) / threads))
        let prepared = Mutex<[[Self]]>(Array(repeating: [], count: batches.count))
        DispatchQueue.concurrentPerform(iterations: batches.count) { position in
            let batch = batches[position].indexed().compactMap { index, path in
                let style = path.strokeStyle
                let dots = path.strokeWidth.isFinite && path.strokeWidth > 0 && (style.startCap != .butt || style.endCap != .butt)
                return PreparedGeometry(path.subpaths, configuration: configuration, dots: dots).map { geometry in
                    Self(index: index, path: path, geometry: geometry, clips: path.clips.map { clip in PreparedGeometry(clip.subpaths, configuration: configuration) })
                }
            }
            prepared.withLock { $0[position] = batch }
        }
        return prepared.withLock { batches in batches.flatMap(\.self) }
    }
}

public final class VectorScene: Sendable {
    public static let shaders = ShaderBundle(.module, digest: shaderInterfaceDigest)

    @MemberwiseInit(.public) public struct Configuration: Equatable, Sendable {
        public static let standard = Self()

        public var tileSize: UInt32 = 8
        public var parallelPathThreshold: Int = 16
        public var degenerateDistanceSquared: Float = 1e-10
    }

    public let view: vector_view
    public let pathIndices: [Int]
    public let deduplicatedGeometryCount: Int
    let records: VectorRecords
    let arrangement: VectorArrangement
    private let buffers = LatestResult<ObjectIdentifier, VectorSceneBuffers>()

    public var shapes: [vector_shape] { records.shapes }
    public var curves: [vector_curve] { records.curves }
    var images: [any MTLTexture] { Array(records.paints.lazy.compactMap(\.image).uniqued(on: ObjectIdentifier.init)) }
    var imageReads: [PassResourceUsage] { images.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } }

    public init(
        paths: [VectorPath], width: UInt32, height: UInt32, background: SIMD4<Float> = .zero, tolerance: Float = 0x1p-9, configuration: Configuration = .standard,
        transform: simd_float3x3 = matrix_identity_float3x3, encoding: metal_display_encoding = .linear_srgb, dither: Float = 0
    ) {
        let viewport = SIMD2(max(width, 1), max(height, 1))
        let prepared = PreparedPath.prepared(paths, configuration: configuration)
        let built = prepared.reduce(into: (records: VectorRecords(), offsets: [Outline: UInt32]())) { scene, item in
            func intern(_ outline: Outline) -> UInt32 {
                switch scene.offsets[outline] {
                case let offset?: return offset
                case nil:
                    let offset = scene.records.append(points: outline.points, contours: outline.contours.map { ($0.count, $0.closed) })
                    scene.offsets[outline] = offset
                    return offset
                }
            }
            func shape(_ geometry: PreparedGeometry, stroke: UInt32 = vector_shape.absent, paint: UInt32, rule: vector_fill_rule) -> vector_shape {
                vector_shape(
                    transform: .init(rows: (SIMD2(1, 0), SIMD2(0, 1), geometry.origin)), bounds: SIMD4(lowHalf: .zero, highHalf: geometry.outline.extent), first_curve: intern(geometry.outline),
                    curve_count: UInt32(geometry.outline.points.count / 4), stroke: stroke, paint: paint, mask: vector_shape.absent, over: vector_shape.absent, fill_rule: rule, blend_mode: 0,
                    drawn: 0)
            }
            let path = item.path
            let masks = zip(path.clips, item.clips).reduce(vector_shape.absent) { next, clip in
                let (source, geometry) = clip
                let empty = PreparedGeometry(origin: .zero, outline: .init(extent: .zero, points: [], contours: []))
                var mask = shape(geometry ?? empty, paint: scene.records.append(VectorPaint(SIMD4(1, 1, 1, source.opacity))), rule: source.fillRule)
                mask.mask = next
                return scene.records.append(mask)
            }
            let width = path.strokeWidthUnit.pixelLength(of: path.strokeWidth, in: viewport)
            func outlined() -> UInt32 {
                let stroke = scene.records.append(path.strokeStyle, width: width)
                var line = shape(item.geometry, stroke: stroke, paint: scene.records.append(VectorPaint(path.strokeColor)), rule: .non_zero)
                line.blend_mode = UInt16(path.blendMode.rawValue)
                return scene.records.append(line)
            }
            let over = width.isFinite && width > 0 ? outlined() : vector_shape.absent
            var body = shape(item.geometry, paint: scene.records.append(VectorPaint(path.fillColor)), rule: path.fillRule)
            body.mask = masks
            body.over = over
            body.blend_mode = UInt16(path.blendMode.rawValue)
            body.drawn = 1
            scene.records.bodies.append(scene.records.append(body))
        }
        view = vector_view(
            transform: .init(c0: .init(transform.columns.0), c1: .init(transform.columns.1), c2: .init(transform.columns.2)), background: background, width: viewport.x, height: viewport.y,
            tile_size: max(configuration.tileSize, 1), shape_count: UInt32(built.records.shapes.count), segment_capacity: 0, tolerance: Self.drawable(tolerance), dither: dither, encoding: encoding)
        records = built.records
        pathIndices = prepared.map(\.index)
        deduplicatedGeometryCount = built.offsets.count
        arrangement = VectorArrangement(view: view, records: built.records)
    }

    private init(_ scene: VectorScene, view: vector_view, records: VectorRecords) {
        self.view = view
        self.records = records
        pathIndices = scene.pathIndices
        deduplicatedGeometryCount = scene.deduplicatedGeometryCount
        arrangement = scene.arrangement
    }

    public func path(at position: Int) -> vector_shape { records.shapes[Int(records.bodies[position])] }

    public func withTolerance(_ tolerance: Float) -> VectorScene {
        var updated = view
        updated.tolerance = Self.drawable(tolerance)
        return VectorScene(self, view: updated, records: records)
    }

    private static func drawable(_ tolerance: Float) -> Float { max(1 / Float(vector_view.pixelSteps), tolerance) }

    public func painted(
        background: SIMD4<Float>? = nil, masks: (_ pathIndex: Int, _ clipIndex: Int, _ opacity: Float) -> VectorPaint? = { _, _, _ in nil },
        _ transform: (_ pathIndex: Int, _ colors: (fill: SIMD4<Float>, stroke: SIMD4<Float>)) -> (fill: VectorPaint, stroke: VectorPaint, blend: Blending_mode_code)
    ) -> VectorScene {
        var updated = view
        updated.background = background ?? view.background
        let records = zip(pathIndices, records.bodies).reduce(into: records) { records, path in
            let body = Int(path.1)
            let fill = Int(records.shapes[body].paint)
            let line = records.shapes[body].over == vector_shape.absent ? nil : Int(records.shapes[body].over)
            let stroke = line.map { Int(records.shapes[$0].paint) }
            let draw = transform(path.0, (fill: records.paints[fill].tint, stroke: stroke.map { records.paints[$0].tint } ?? .zero))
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
        try RenderingError.requireMatchingExtent(images, target)
        try RenderingError.requireDisjoint(images, from: target)
    }

    func prefersRaster(_ target: any MTLTexture) -> Bool { target.usage.contains(.renderTarget) && !target.usage.contains(.shaderWrite) }

    public func prepared(on ring: FrameRing, using library: PipelineLibrary) async throws(RenderingError) -> Prepared {
        let made = try await buffers.value(for: ObjectIdentifier(library)) { [self] () async throws(RenderingError) in
            let outlines = try await arrangement.outlines.value(for: VectorOutlines.Key(library: ObjectIdentifier(library), tolerance: view.tolerance)) { () async throws(RenderingError) in
                try await VectorOutlines(of: self, on: ring, using: library)
            }
            return try await VectorSceneBuffers(of: self, over: outlines, on: ring)
        }
        return Prepared(scene: self, buffers: made)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension vector_shape { static let absent = UInt32(absentIndex) }

extension Pass {
    public static func vector(_ scene: VectorScene, into target: any MTLTexture) -> Self {
        .awaiting { renderer, ring async throws(RenderingError) in
            try await scene.prepared(on: ring, using: renderer.pipelineLibrary(bundle: VectorScene.shaders)).passes(into: target)
        }
    }
}
