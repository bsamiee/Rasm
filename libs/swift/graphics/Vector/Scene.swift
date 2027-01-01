internal import Algorithms
internal import Concurrency
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization
public import VectorLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct VectorView: Equatable, Sendable {
    public var extent: SIMD2<UInt32>
    public var transform: simd_float3x3 = matrix_identity_float3x3
    public var background: SIMD4<Float> = .zero
    public var origin: SIMD2<UInt32> = .zero
    public var place: SIMD2<UInt32> = .zero
    public var nodes: Range<Int>? = nil
    public var regions: UInt32 = 16
    public var flatness: Float = 0x1p-9
    public var spread: Float = 0
    public var dither: Float = 0
    public var tracesStrokes: Bool = false
    public var viewport: SIMD2<Float> = .zero

    public func cropped(toPageColumns columns: Range<UInt32>, rows: Range<UInt32>) throws(RenderingError) -> Self? {
        let low = pointwiseMax(origin, SIMD2(columns.lowerBound, rows.lowerBound))
        let high = pointwiseMin(origin &+ extent, SIMD2(columns.upperBound, rows.upperBound))
        return try cropped(from: low, to: high)
    }

    fileprivate func cropped(from low: SIMD2<UInt32>, to high: SIMD2<UInt32>) throws(RenderingError) -> Self? {
        let parent = try record(of: 0..<0)
        var view = self
        view.viewport = vector_view_changed(parent, .empty).viewport
        (view.origin, view.extent, view.place) = (low, high &- low, place &+ (low &- origin))
        return all(low .< high) ? view : nil
    }

    public func showing(_ change: vector_change) throws(RenderingError) -> Self? {
        let parent = try record(of: 0..<0)
        let isMeasured = change.margin >= 0 && change.viewport_margin >= 0 && !change.bounds.indices.contains { side in change.bounds[side].isNaN }
        try RenderingError.require(change.isEmpty || isMeasured, .parameters)
        let part = vector_view_changed(parent, change)
        var view = self
        view.viewport = part.viewport
        (view.origin, view.extent, view.place) = (SIMD2(part.origin.0, part.origin.1), SIMD2(part.extent.0, part.extent.1), SIMD2(part.place.0, part.place.1))
        return view.extent.min() == 0 ? nil : view
    }

    fileprivate func record(in drawing: VectorDrawing) throws(RenderingError) -> vector_view {
        let selected = nodes.map { nodes in nodes.isEmpty ? drawing.nodeCount..<drawing.nodeCount : nodes } ?? 0..<0
        try RenderingError.require(selected.lowerBound >= 0 && selected.upperBound <= drawing.nodeCount, .parameters)
        return try record(of: selected)
    }

    private func record(of shown: Range<Int>) throws(RenderingError) -> vector_view {
        let page = SIMD2<Double>(origin) + SIMD2<Double>(extent)
        let sheet = SIMD2<Double>(place) + SIMD2<Double>(extent)
        let (x, y, z) = transform.columns
        try RenderingError.require(x.isFinite && y.isFinite && z.isFinite && viewport.isFinite && background.isFinite && spread >= 0, .parameters)
        try RenderingError.require(extent.min() > 0 && page.max() + Double(spread.rounded(.up)) <= Double(Int32.max) && sheet.max() <= Double(UInt32.max), .parameters)
        return vector_view(
            transform: .init(c0: .init(x), c1: .init(y), c2: .init(z)), background: background, origin: (origin.x, origin.y), extent: (extent.x, extent.y), place: (place.x, place.y),
            first_node: UInt32(shown.lowerBound), node_count: UInt32(shown.count), regions: regions, flatness: flatness, spread: spread, dither: dither, strokes: tracesStrokes ? 1 : 0,
            viewport: viewport)
    }
}

public final class VectorScene: Sendable {
    final class Preparation: Sendable {
        let views: [VectorView]
        let memory: UInt64?
        let ready = Mutex<Prepared?>(nil)
        let tasks = SharedTasks<ObjectIdentifier, Prepared, RenderingError>()

        init(_ views: [VectorView], memory: UInt64?) { (self.views, self.memory) = (views, memory) }
    }

    public static let shaders = ShaderBundle(.module, digest: shaderInterfaceDigest)

    public let drawing: VectorDrawing
    public let views: [VectorView]
    public let memory: UInt64?

    private let preparation: Preparation

    public init(_ drawing: VectorDrawing, views: [VectorView], memory: UInt64? = nil) {
        let preparation = drawing.preparation(for: views, memory: memory)
        (self.drawing, self.views, self.memory, self.preparation) = (drawing, preparation.views, memory, preparation)
    }

    public convenience init(_ drawing: VectorDrawing, view: VectorView, memory: UInt64? = nil) { self.init(drawing, views: [view], memory: memory) }

    public func showing(_ change: vector_change) throws(RenderingError) -> VectorScene? { try cropped { view throws(RenderingError) in try view.showing(change) } }

    public func cropped(toPageColumns columns: Range<UInt32>, rows: Range<UInt32>) throws(RenderingError) -> VectorScene? {
        try cropped { view throws(RenderingError) in try view.cropped(toPageColumns: columns, rows: rows) }
    }

    private func cropped(_ select: (VectorView) throws(RenderingError) -> VectorView?) throws(RenderingError) -> VectorScene? {
        try RenderingError.require(Double(views.count), in: 1...Double(vector_item_limit), at: "view_count")
        let parts = try views.map(select)
        let empty = (low: SIMD2<UInt32>(repeating: .max), high: SIMD2<UInt32>.zero)
        let preceding = parts.lazy.reductions(empty) { bounds, part in
            part.map { view in (low: pointwiseMin(bounds.low, view.place), high: pointwiseMax(bounds.high, view.place &+ view.extent)) } ?? bounds
        }
        let cropped = try zip(views.indices, preceding).map { index, bounds throws(RenderingError) -> VectorView? in
            let (view, part) = (views[index], parts[index])
            let first = pointwiseMax(bounds.low, view.place)
            let end = pointwiseMin(bounds.high, view.place &+ view.extent)
            let start = pointwiseMin(first, part?.place ?? first)
            let finish = pointwiseMax(end, part.map { $0.place &+ $0.extent } ?? end)
            return try all(first .< end) ? view.cropped(from: view.origin &+ (start &- view.place), to: view.origin &+ (finish &- view.place)) : part
        }.compactMap(\.self)
        return cropped.isEmpty ? nil : VectorScene(drawing, views: cropped, memory: memory)
    }

    public func prepared(on ring: FrameRing, using library: PipelineLibrary) async throws(RenderingError) -> Prepared {
        try RenderingError.checkCancellation()
        try RenderingError.require(ring.device === library.device, .sameDevice)
        try RenderingError.require(Double(views.count), in: 1...Double(vector_item_limit), at: "view_count")
        switch preparation.ready.withLock({ $0 }) {
        case let held? where held.library === library:
            try RenderingError.checkCancellation()
            return held
        default:
            return try await preparation.tasks.value(for: ObjectIdentifier(library)) { [self] () async throws(RenderingError) in
                let prior = preparation.ready.withLock { $0 }
                switch prior {
                case let held? where held.library === library: return held
                default:
                    let hint = drawing.storage.counts.withLock { $0 }
                    var made = try await Prepared(self, using: library, hint: hint)
                    while try await made.count(on: ring) {}
                    let displaced = try preparation.ready.withLock { held throws(RenderingError) -> Prepared? in
                        try RenderingError.checkCancellation()
                        return held?.library === prior?.library ? exchange(&held, with: made) : nil
                    }
                    extendLifetime(displaced)
                    drawing.storage.counts.withLock { words in words = words.isTriviallyIdentical(to: hint) ? made.counts : words }
                    return made
                }
            }
        }
    }
}

extension VectorScene {
    public struct Prepared: Sendable {
        private let block: any MTLBuffer
        private let images: [any MTLTexture]
        private let inks: UInt32
        private let views: [vector_view]
        private let memory: UInt64
        fileprivate let library: PipelineLibrary
        private(set) var kept: [vector_picture_role: Pass.Plan.Resource]
        fileprivate var counts: [UInt32]

        fileprivate init(_ scene: VectorScene, using library: PipelineLibrary, hint: [UInt32]) async throws(RenderingError) {
            let drawing = scene.drawing
            (images, inks, self.library, memory) = (drawing.storage.images, drawing.inks, library, scene.memory ?? 0)
            views = try scene.views.map { view throws(RenderingError) in
                try RenderingError.checkCancellation()
                return try view.record(in: drawing)
            }
            let (buffer, reads) = try await drawing.uploaded(on: library.device)
            block = buffer
            kept = [.drawing: .buffer(buffer, accesses: reads)]
            counts = hint
        }

        private var background: MTLClearColor {
            let color = SIMD4<Double>(views[0].background)
            return MTLClearColorMake(color.x * color.w, color.y * color.w, color.z * color.w, color.w)
        }

        fileprivate mutating func count(on ring: FrameRing) async throws(RenderingError) -> Bool {
            try RenderingError.checkCancellation()
            let results = try await plan().run(label: "VectorTables", on: ring)
            try RenderingError.checkCancellation()
            let feedback = results[vector_picture_role.counts]
            let roles: ClosedRange<UInt32>
            switch feedback {
            case .some:
                let words = try unsafe results.rows(of: UInt32.self, for: vector_picture_role.counts)
                try RenderingError.require(!words.isEmpty && results[vector_picture_role.lists] != nil, .unavailable(.plan))
                try RenderingError.require(kept[.lists] == nil || counts != words, .unavailable(.plan))
                counts = words
                roles = vector_picture_role.levels.rawValue...vector_picture_role.edges.rawValue
            case nil:
                try RenderingError.require(!counts.isEmpty && kept[.lists] != nil, .unavailable(.plan))
                roles = vector_picture_role.areas.rawValue...vector_picture_role.ramps.rawValue
            }
            roles.lazy.compactMap { vector_picture_role(rawValue: $0) }.forEach { role in kept[role] = results[role] }
            return feedback != nil
        }

        private func plan(writing results: [vector_picture_role: Pass.Plan.Resource] = [:], blending: Bool = false, asking question: (query: vector_query, points: any MTLBuffer)? = nil) -> Pass.Plan {
            var reading = kept
            reading[.points] = question.map { .buffer($0.points, accesses: []) }
            let query = question?.query ?? vector_query()
            return Pass.Plan(reading: reading, writing: results, making: question == nil ? [] : [.hits], library: .pipeline(library)) {
                [block, views, memory, counts] request, storage, room, refusal in
                withExtendedLifetime(block) {
                    views.withUnsafeBufferPointer { views in
                        counts.withUnsafeBytes { counts in
                            var viewing = unsafe vector_viewing(
                                drawing: block.contents(), views: views.baseAddress, view_count: views.count, counts: counts.isEmpty ? nil : counts.baseAddress, counts_size: counts.count,
                                scratch: memory, blended: blending ? 1 : 0, reserved: 0, query: query)
                            return unsafe vector_picture_plan(&viewing, request, storage, room, refusal)
                        }
                    }
                }
            }
        }

        // --- [DRAWING]

        public func passes(into results: [vector_picture_role: any MTLTexture], blending: Bool = false) throws(RenderingError) -> [Pass] {
            let targets = results.values
            let sheet = try RenderingError.require(targets.first, or: .unmet(.parameters))
            try RenderingError.require(sheet.device === library.device, .sameDevice)
            try RenderingError.requireMatchingExtent(Array(targets), sheet)
            let color = results.count == 1 && results[.color] != nil
            try RenderingError.require(!blending || color, .parameters)
            let writable = results.allSatisfy { role, texture in
                let supported =
                    switch role {
                    case .color: inks == 0
                    case .inks: inks > 0
                    case .later_inks: inks > 4
                    case .distance, .multichannel_distance: views.allSatisfy { view in view.spread >= Float.leastNormalMagnitude }
                    case .stroke: views.allSatisfy { view in view.strokes != 0 }
                    case .coverage, .identity: true
                    default: false
                    }
                let layout = texture.pixelFormat.layout
                let compatible = role == .identity ? layout.component == .uint && layout.sampled == .uint : layout.sampled == .float && !layout.has_depth
                return supported && compatible && layout.block.width == 1 && layout.block.height == 1 && texture.storageMode != .memoryless
            }
            try RenderingError.require(writable, .parameters)
            let disjoint = targets.indices.allSatisfy { index in !chain(images, targets[..<index]).contains { StorageIdentity.overlaps($0, targets[index]) } }
            try RenderingError.require(disjoint, .disjointStorage)
            let render = blending || !targets.allSatisfy { $0.allows(.shaderWrite) }
            try RenderingError.require(!render || color && sheet.allows(.renderTarget) && (blending || fills(sheet)), .textureUsage(blending ? .renderTarget : .shaderWrite))
            let draw = Pass.plan(plan(writing: results.mapValues { .texture($0) }, blending: render))
            return render && !blending ? [.render(into: sheet, clear: background, label: "VectorBackground"), draw] : [draw]
        }

        private func fills(_ target: any MTLTexture) -> Bool {
            let (place, extent) = (views[0].place, views[0].extent)
            let shown = SIMD4<UInt32>(place.0, place.1, extent.0, extent.1)
            return views.count == 1 && shown == SIMD4<UInt32>(0, 0, UInt32(target.width), UInt32(target.height))
        }

        // --- [PICKING]

        @concurrent public func hits(at points: [SIMD2<Float>], within reach: Float = 0, upTo count: Int = 1, in view: Int = 0, on ring: FrameRing) async throws(RenderingError) -> [[vector_hit]] {
            try RenderingError.checkCancellation()
            switch points.first {
            case nil: return []
            case .some: break
            }
            try RenderingError.require(ring.device === library.device, .sameDevice)
            try RenderingError.require(Double(view), in: 0...Double(views.count - 1), at: "query.view")
            try RenderingError.require(Double(points.count), in: 1...Double(vector_item_limit), at: "query.point_count")
            try RenderingError.require(Double(count), in: 1...Double(vector_hit_limit), at: "query.hit_count")
            try RenderingError.require(Double(reach), in: 0...Double(vector_reach_limit), at: "query.reach")
            try RenderingError.require(points.allSatisfy(\.isFinite), .parameters)
            let rows = points.count * count
            let bytes = max(rows * MemoryLayout<vector_hit>.stride, points.count * MemoryLayout<SIMD2<Float>>.stride)
            try RenderingError.require(bytes <= ring.device.maxBufferLength, .capacity(bytes, limit: ring.device.maxBufferLength))
            let query = vector_query(view: UInt32(view), point_count: UInt32(points.count), hit_count: UInt32(count), reach: reach)
            try RenderingError.checkCancellation()
            let positions = try ring.device.buffer(copying: points.span)
            let results = try await plan(asking: (query, positions)).run(label: "VectorQuery", on: ring)
            try RenderingError.checkCancellation()
            let absent = UInt32(vector_shape.absent_index)
            return try unsafe results.withRows(of: vector_hit.self, for: vector_picture_role.hits, in: 0..<rows) { hits throws(RenderingError) in
                try hits.indices.chunks(ofCount: count).map { group throws(RenderingError) in
                    try RenderingError.checkCancellation()
                    let present = group.prefix { index in hits[index].copy != absent }
                    return hits.extracting(present).withUnsafeBufferPointer { rows in unsafe Array(rows) }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RenderingError {
    static func require(_ value: Double, in range: ClosedRange<Double>, at field: String) throws(RenderingError) {
        try require(range.contains(value), .refused(.init(value, outside: range, at: field, titled: field)))
    }
}

extension Pass {
    public static func vector(_ scene: VectorScene, into results: [vector_picture_role: any MTLTexture], blending: Bool = false) -> Self {
        .awaiting { renderer, ring async throws(RenderingError) in
            try await scene.prepared(on: ring, using: renderer.pipelineLibrary(opening: VectorScene.shaders)).passes(into: results, blending: blending)
        }
    }

    public static func vector(_ scene: VectorScene, into target: any MTLTexture, blending: Bool = false) -> Self {
        vector(scene, into: [(scene.drawing.inks == 0 ? .color : .inks): target], blending: blending)
    }
}
