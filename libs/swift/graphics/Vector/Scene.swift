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

    public func showing(_ change: vector_change) throws(RenderingError) -> Self? {
        let parent = try record(of: 0..<0)
        let isMeasured = change.margin >= 0 && change.viewport_margin >= 0 && !change.bounds.indices.contains { side in change.bounds[side].isNaN }
        try RenderingError.require(change.isEmpty || isMeasured, .parameters)
        let part = change.isEmpty ? vector_view() : vector_view_changed(parent, change)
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
            transform: .init(c0: .init(transform.columns.0), c1: .init(transform.columns.1), c2: .init(transform.columns.2)), background: background, origin: (origin.x, origin.y),
            extent: (extent.x, extent.y), place: (place.x, place.y), first_node: UInt32(shown.lowerBound), node_count: UInt32(shown.count), regions: regions, flatness: flatness, spread: spread,
            dither: dither, strokes: tracesStrokes ? 1 : 0, viewport: viewport)
    }
}

public final class VectorScene: Sendable {
    public static let shaders = ShaderBundle(.module, digest: shaderInterfaceDigest)

    public let drawing: VectorDrawing
    public let views: [VectorView]
    public let memory: UInt64?

    private let ready = Mutex<Prepared?>(nil)
    private let preparations = SharedTasks<ObjectIdentifier, (value: Prepared, observed: (prior: VectorDrawing.Counts?, hint: VectorDrawing.Counts?)?), RenderingError>()

    public init(_ drawing: VectorDrawing, views: [VectorView], memory: UInt64? = nil) {
        self.drawing = drawing
        self.views = views
        self.memory = memory
    }

    public convenience init(_ drawing: VectorDrawing, view: VectorView, memory: UInt64? = nil) { self.init(drawing, views: [view], memory: memory) }

    public func prepared(on ring: FrameRing, using library: PipelineLibrary) async throws(RenderingError) -> Prepared {
        try RenderingError.checkCancellation()
        try RenderingError.require(ring.device === library.device, .sameDevice)
        try RenderingError.require(Double(views.count), in: 1...Double(vector_item_limit), at: "view_count")
        switch ready.withLock({ held in held?.library === library ? held : nil }) {
        case let held?:
            try RenderingError.checkCancellation()
            return held
        case nil:
            let result = try await preparations.value(for: ObjectIdentifier(library)) { [self] () async throws(RenderingError) in
                let (prior, hint) = ready.withLock { prepared in (prepared, drawing.counts.withLock { $0 }) }
                switch prior {
                case let held? where held.library === library: return (held, nil)
                default:
                    var made = try Prepared(self, using: library, hint: hint)
                    while try await made.count(on: ring) {}
                    return (made, (prior?.counts, hint))
                }
            }
            let (value, displaced) = try ready.withLock { held throws(RenderingError) -> (Prepared, Prepared?) in
                try RenderingError.checkCancellation()
                switch (held, result.observed) {
                case (let existing?, _) where existing.library === library: return (existing, nil)
                case (_, let observed?) where held?.counts === observed.prior:
                    let previous = held
                    held = result.value
                    drawing.counts.withLock { hint in hint = hint === observed.hint ? result.value.counts : hint }
                    return (result.value, previous)
                default: return (result.value, nil)
                }
            }
            extendLifetime(displaced)
            return value
        }
    }
}

extension VectorScene {
    public struct Prepared: Sendable {
        private static let roles = (vector_picture_role.levels.rawValue...vector_picture_role.ramps.rawValue).compactMap { role in vector_picture_role(rawValue: role) }

        private let drawing: VectorDrawing
        private let views: [vector_view]
        private let memory: UInt64
        fileprivate let library: PipelineLibrary
        private(set) var kept: [vector_picture_role: Pass.Plan.Resource]
        fileprivate var counts: VectorDrawing.Counts?

        fileprivate init(_ scene: VectorScene, using library: PipelineLibrary, hint: VectorDrawing.Counts?) throws(RenderingError) {
            let drawing = scene.drawing
            try RenderingError.require(drawing.images.allSatisfy { image in image.device === library.device }, .sameDevice)
            try RenderingError.require(drawing.images.allSatisfy { image in image.textureType == .type2D }, .textureType(.type2D))
            try RenderingError.require(drawing.images.allSatisfy { image in image.allows(.shaderRead) }, .textureUsage(.shaderRead))
            let images = drawing.images.map { image in PassResourceUsage(resource: image, access: .read(stages: .dispatch)) }
            (self.drawing, self.library, memory) = (drawing, library, scene.memory ?? 0)
            views = try scene.views.map { view throws(RenderingError) in try view.record(in: drawing) }
            kept = [.drawing: .buffer(try drawing.buffer(on: library.device), accesses: images)]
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
            let counting = feedback != nil
            let roles = Self.roles.filter { role in (role.rawValue <= vector_picture_role.edges.rawValue) == counting }
            switch feedback {
            case .some:
                let words = try unsafe results.rows(of: UInt32.self, for: vector_picture_role.counts)
                try RenderingError.require(!words.isEmpty && results[vector_picture_role.lists] != nil, .unavailable(.plan))
                try RenderingError.require(kept[.lists] == nil || counts?.words != words, .unavailable(.plan))
                counts = VectorDrawing.Counts(words)
                kept = kept.filter { role, _ in role == .drawing }
            case nil: try RenderingError.require(counts != nil && kept[.lists] != nil, .unavailable(.plan))
            }
            kept.merge(roles.compactMap { role in results[role].map { resource in (role, resource) } }) { _, made in made }
            return counting
        }

        private func plan(
            writing results: [vector_picture_role: Pass.Plan.Resource] = [:], blending: Bool = false, asking query: vector_query = vector_query(), at points: [SIMD2<Float>] = []
        ) -> Pass.Plan {
            let asked: [vector_picture_role: Pass.Plan.Resource] = points.isEmpty ? [:] : [.points: .array(points)]
            let reading = kept.merging(asked) { _, point in point }
            let words = counts?.words ?? []
            return Pass.Plan(reading: reading.mapValues(Optional.some), writing: results, making: points.isEmpty ? [] : [.hits], library: .pipeline(library)) {
                [drawing, views, memory] request, storage, room, refusal in
                drawing.block.withUnsafeBytes { block in
                    views.withUnsafeBufferPointer { views in
                        words.withUnsafeBytes { counts in
                            var viewing = unsafe vector_viewing(
                                drawing: block.baseAddress.unsafelyUnwrapped, views: views.baseAddress, view_count: views.count, counts: counts.isEmpty ? nil : counts.baseAddress,
                                counts_size: counts.count, scratch: memory, blended: blending ? 1 : 0, reserved: 0, query: query)
                            return unsafe vector_picture_plan(&viewing, request, storage, room, refusal)
                        }
                    }
                }
            }
        }

        // --- [DRAWING]

        public func passes(into results: [vector_picture_role: any MTLTexture], blending: Bool = false) throws(RenderingError) -> [Pass] {
            let sheet = try RenderingError.require(results.values.first, or: .unmet(.parameters))
            try RenderingError.require(sheet.device === library.device, .sameDevice)
            try RenderingError.requireMatchingExtent(Array(results.values), sheet, sampling: drawing.images)
            try RenderingError.require(!blending || (results.count == 1 && results[.color] != nil), .parameters)
            var bound = drawing.images
            try results.forEach { role, texture throws(RenderingError) in
                let supported =
                    switch role {
                    case .color: drawing.inks == 0
                    case .inks: drawing.inks > 0
                    case .later_inks: drawing.inks > 4
                    case .distance, .multichannel_distance: views.allSatisfy { view in view.spread >= Float.leastNormalMagnitude }
                    case .stroke: views.allSatisfy { view in view.strokes != 0 }
                    case .coverage, .identity: true
                    default: false
                    }
                let layout = texture.pixelFormat.layout
                let compatible = role == .identity ? layout.component == .uint && layout.sampled == .uint : layout.sampled == .float && !layout.has_depth
                try RenderingError.require(supported && compatible, .parameters)
                try RenderingError.requireDisjoint(bound, from: texture)
                bound.append(texture)
            }
            func pass(blending: Bool) -> Pass { .plan(plan(writing: results.mapValues { target in .texture(target) }, blending: blending)) }
            return switch (blending, results.count == 1 ? results[.color] : nil) {
            case (true, let target?) where target.allows(.renderTarget): [pass(blending: true)]
            case (false, _) where results.values.allSatisfy { target in target.allows(.shaderWrite) }: [pass(blending: false)]
            case (false, let target?) where target.allows(.renderTarget) && fills(target): [.render(into: target, clear: background, label: "VectorBackground"), pass(blending: true)]
            default: throw .unmet(.textureUsage(blending ? .renderTarget : .shaderWrite))
            }
        }

        private func fills(_ target: any MTLTexture) -> Bool {
            let (place, extent) = (views[0].place, views[0].extent)
            let shown = SIMD4<UInt32>(place.0, place.1, extent.0, extent.1)
            return views.count == 1 && shown == SIMD4<UInt32>(0, 0, UInt32(target.width), UInt32(target.height))
        }

        // --- [PICKING]

        public func hits(at points: [SIMD2<Float>], within reach: Float = 0, upTo count: Int = 1, in view: Int = 0, on ring: FrameRing) async throws(RenderingError) -> [[vector_hit]] {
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
            let results = try await plan(asking: query, at: points).run(label: "VectorQuery", on: ring)
            try RenderingError.checkCancellation()
            let absent = UInt32(vector_shape.absent_index)
            return try unsafe results.withRows(of: vector_hit.self, for: vector_picture_role.hits, in: 0..<rows) { hits in
                hits.indices.chunks(ofCount: count).map { group in group.prefix { index in hits[index].copy != absent }.map { index in hits[index] } }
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
            try await scene.prepared(on: ring, using: renderer.pipelineLibrary(bundle: VectorScene.shaders)).passes(into: results, blending: blending)
        }
    }

    public static func vector(_ scene: VectorScene, into target: any MTLTexture, blending: Bool = false) -> Self {
        vector(scene, into: [(scene.drawing.inks == 0 ? .color : .inks): target], blending: blending)
    }
}
