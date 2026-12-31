internal import Algorithms
internal import Concurrency
internal import Containers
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
        let ends = [origin, place].map { corner in SIMD2<Int64>(truncatingIfNeeded: corner) &+ SIMD2<Int64>(truncatingIfNeeded: extent) }
        let isMeasured = change.margin >= 0 && change.viewport_margin >= 0 && !change.bounds.indices.contains { side in change.bounds[side].isNaN }
        try RenderingError.require(ends.allSatisfy { end in end.max() <= UInt32.max } && (change.isEmpty || isMeasured), .parameters)
        let part = change.isEmpty ? vector_view() : vector_view_changed(record(of: 0..<0), change)
        var view = self
        view.viewport = part.viewport
        (view.origin, view.extent, view.place) = (SIMD2(part.origin.0, part.origin.1), SIMD2(part.extent.0, part.extent.1), SIMD2(part.place.0, part.place.1))
        return view.extent.min() == 0 ? nil : view
    }

    fileprivate func record(in drawing: VectorDrawing) -> vector_view { record(of: nodes.map { nodes in nodes.isEmpty ? drawing.nodeCount..<drawing.nodeCount : nodes } ?? 0..<0) }

    private func record(of shown: Range<Int>) -> vector_view {
        vector_view(
            transform: .init(c0: .init(transform.columns.0), c1: .init(transform.columns.1), c2: .init(transform.columns.2)), background: background, origin: (origin.x, origin.y),
            extent: (extent.x, extent.y), place: (place.x, place.y), first_node: UInt32(clamping: shown.lowerBound), node_count: UInt32(clamping: shown.count), regions: regions, flatness: flatness,
            spread: spread, dither: dither, strokes: tracesStrokes ? 1 : 0, viewport: viewport)
    }
}

public final class VectorScene: Sendable {
    public static let shaders = ShaderBundle(.module, digest: shaderInterfaceDigest)

    public let drawing: VectorDrawing
    public let views: [VectorView]
    public let memory: UInt64?
    private let ready = Mutex(BoundedCache<ObjectIdentifier, Prepared>())
    private let preparations = SharedTasks<ObjectIdentifier, Prepared, RenderingError>()

    public init(_ drawing: VectorDrawing, views: [VectorView], memory: UInt64? = nil) {
        self.drawing = drawing
        self.views = views
        self.memory = memory
    }

    public convenience init(_ drawing: VectorDrawing, view: VectorView, memory: UInt64? = nil) { self.init(drawing, views: [view], memory: memory) }

    public func prepared(on ring: FrameRing, using library: PipelineLibrary) async throws(RenderingError) -> Prepared {
        let key = ObjectIdentifier(library)
        switch ready.withLock({ held in held[key] }) {
        case let held?: return held
        case nil:
            return try await preparations.value(for: key) { [self] () async throws(RenderingError) in
                var made = try Prepared(self, using: library)
                while try await made.count(on: ring) {}
                return ready.value(forKey: key) { made }
            }
        }
    }
}

// --- [PREPARATION]

extension VectorScene {
    public struct Prepared: Sendable {
        private static let roles = (vector_picture_role.levels.rawValue...vector_picture_role.ramps.rawValue).compactMap { role in vector_picture_role(rawValue: role) }

        private let drawing: VectorDrawing
        private let views: [vector_view]
        private let memory: UInt64
        private let library: PipelineLibrary
        private(set) var kept: [vector_picture_role: Pass.Plan.Resource]
        private var counts: [UInt32]

        fileprivate init(_ scene: VectorScene, using library: PipelineLibrary) throws(RenderingError) {
            let drawing = scene.drawing
            try RenderingError.require(drawing.images.allSatisfy { image in image.allows(.shaderRead) }, .textureUsage(.shaderRead))
            let images = drawing.images.map { image in PassResourceUsage(resource: image, access: .read(stages: .dispatch)) }
            (self.drawing, self.library, memory) = (drawing, library, scene.memory ?? 0)
            views = scene.views.map { view in view.record(in: drawing) }
            kept = [.drawing: .buffer(try drawing.buffer(on: library.device), accesses: images)]
            counts = drawing.counts.withLock { counts in counts }
        }

        fileprivate mutating func count(on ring: FrameRing) async throws(RenderingError) -> Bool {
            let results = try await plan().run(label: "VectorTables", on: ring)
            let made = Self.roles.compactMap { role in results[role].map { resource in (role, resource) } }
            let found = try results[vector_picture_role.counts].map { _ throws(RenderingError) in try unsafe results.rows(of: UInt32.self, for: vector_picture_role.counts) }
            let isCounting = found != nil
            kept = kept.filter { role, _ in !isCounting || role == .drawing }.merging(made) { _, made in made }
            counts = found ?? counts
            drawing.counts.withLock { held in held = counts }
            return isCounting
        }

        private func plan(
            writing results: [vector_picture_role: Pass.Plan.Resource] = [:], blending: Bool = false, asking query: vector_query = vector_query(), at points: [SIMD2<Float>] = []
        ) -> Pass.Plan {
            let asked: [vector_picture_role: Pass.Plan.Resource] = points.isEmpty ? [:] : [.points: .array(points)]
            let reading = kept.merging(asked) { _, point in point }
            let size = counts.count * MemoryLayout<UInt32>.stride
            return Pass.Plan(reading: reading.mapValues(Optional.some), writing: results, making: points.isEmpty ? [] : [.hits], library: .pipeline(library)) {
                [drawing, views, counts, memory] request, storage, room, refusal in
                drawing.block.withUnsafeBytes { block in
                    RecordArena.with { arena in
                        var viewing = unsafe vector_viewing(
                            drawing: block.baseAddress.unsafelyUnwrapped, views: arena.buffer(views), view_count: views.count, counts: arena.buffer(counts), counts_size: size, scratch: memory,
                            blended: blending ? 1 : 0, reserved: 0, query: query)
                        return unsafe vector_picture_plan(&viewing, request, storage, room, refusal)
                    }
                }
            }
        }

        // --- [DRAWING]

        public func passes(into results: [vector_picture_role: any MTLTexture], blending: Bool = false) throws(RenderingError) -> [Pass] {
            try RenderingError.requireMatchingExtent(Array(results.values), RenderingError.require(results.values.first, or: .unmet(.parameters)), sampling: drawing.images)
            func pass(blending: Bool) -> Pass { .plan(plan(writing: results.mapValues { target in .texture(target) }, blending: blending)) }
            return switch (blending, results.count == 1 ? results[.color] : nil) {
            case (true, let target?) where target.allows(.renderTarget): [pass(blending: true)]
            case (false, _) where results.values.allSatisfy { target in target.allows(.shaderWrite) }: [pass(blending: false)]
            case (false, let target?) where target.allows(.renderTarget) && fills(target): [.render(into: target, clear: background, label: "VectorBackground"), pass(blending: true)]
            default: throw .unmet(.textureUsage(blending ? .renderTarget : .shaderWrite))
            }
        }

        private var background: MTLClearColor {
            let color = SIMD4<Double>(views[0].background)
            return MTLClearColorMake(color.x * color.w, color.y * color.w, color.z * color.w, color.w)
        }

        private func fills(_ target: any MTLTexture) -> Bool {
            let (place, extent) = (views[0].place, views[0].extent)
            let shown = SIMD4<UInt32>(place.0, place.1, extent.0, extent.1)
            return views.count == 1 && shown == SIMD4<UInt32>(0, 0, UInt32(target.width), UInt32(target.height))
        }

        // --- [PICKING]

        public func hits(at points: [SIMD2<Float>], within reach: Float = 0, upTo count: Int = 1, in view: Int = 0, on ring: FrameRing) async throws(RenderingError) -> [[vector_hit]] {
            try RenderingError.require(points.allSatisfy(\.isFinite), .parameters)
            let query = vector_query(view: UInt32(truncatingIfNeeded: view), point_count: UInt32(clamping: points.count), hit_count: UInt32(clamping: count), reach: reach)
            let results = try await points.isEmpty ? nil : plan(asking: query, at: points).run(label: "VectorQuery", on: ring)
            let found: [vector_hit] = try unsafe results?.rows(of: vector_hit.self, for: vector_picture_role.hits, in: 0..<(points.count * count)) ?? []
            let absent = UInt32(vector_shape.absent_index)
            return found.chunks(ofCount: max(count, 1)).map { hits in Array(hits.prefix { hit in hit.copy != absent }) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
