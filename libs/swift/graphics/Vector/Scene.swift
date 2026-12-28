internal import Algorithms
internal import Concurrency
internal import Foundation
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

    public func showing(_ change: vector_change) -> Self? {
        let part = vector_view_changed(record(of: 0..<0), change)
        var view = self
        view.viewport = part.viewport
        (view.origin, view.extent, view.place) = (SIMD2(part.origin.0, part.origin.1), SIMD2(part.extent.0, part.extent.1), SIMD2(part.place.0, part.place.1))
        return part.extent.0 > 0 && part.extent.1 > 0 ? view : nil
    }

    fileprivate func record(in drawing: VectorDrawing) -> vector_view {
        record(of: nodes.map { nodes in nodes.isEmpty ? drawing.nodeCount..<drawing.nodeCount : nodes } ?? 0..<0)
    }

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
    private let latest = Mutex<(library: PipelineLibrary, tables: Tables)?>(nil)
    private let preparations = SharedTasks<ObjectIdentifier, Tables, RenderingError>()

    public init(_ drawing: VectorDrawing, views: [VectorView], memory: UInt64? = nil) {
        self.drawing = drawing
        self.views = views
        self.memory = memory
    }

    public convenience init(_ drawing: VectorDrawing, view: VectorView, memory: UInt64? = nil) { self.init(drawing, views: [view], memory: memory) }

    // --- [PREPARATION]

    struct Tables: Sendable {
        fileprivate static let roles = (vector_picture_role.levels.rawValue...vector_picture_role.ramps.rawValue).compactMap { role in vector_picture_role(rawValue: role) }

        let kept: [vector_picture_role: Pass.Plan.Resource]
        fileprivate let counts: [UInt32]
    }

    public func prepared(on ring: FrameRing, using library: PipelineLibrary) async throws(RenderingError) -> Prepared {
        try RenderingError.require(!views.isEmpty, .parameters)
        try RenderingError.require(drawing.images.allSatisfy { image in image.allows(.shaderRead) }, .textureUsage(.shaderRead))
        let tables: Tables =
            switch latest.withLock({ $0 }) {
            case let held? where held.library === library: held.tables
            default:
                try await preparations.value(for: ObjectIdentifier(library)) { [self] () async throws(RenderingError) in
                    let block = try drawing.buffer(on: library.device)
                    let images = drawing.images.map { image in PassResourceUsage(resource: image, access: .read(stages: .dispatch)) }
                    let known = drawing.counts.withLock { counts in counts }
                    let made = try await prepare([.drawing: .buffer(block, accesses: images)], counts: known, on: ring, using: library)
                    drawing.counts.withLock { counts in counts = made.counts }
                    latest.withLock { held in held = (library: library, tables: made) }
                    return made
                }
            }
        return Prepared(scene: self, tables: tables, library: library)
    }

    private func prepare(
        _ drawing: [vector_picture_role: Pass.Plan.Resource], keeping kept: [vector_picture_role: Pass.Plan.Resource] = [:], counts: [UInt32] = [], on ring: FrameRing,
        using library: PipelineLibrary
    ) async throws(RenderingError) -> Tables {
        let held = drawing.merging(kept) { drawing, _ in drawing }
        let results = try await plan(over: Tables(kept: held, counts: counts), using: library).run(label: "VectorTables", on: ring)
        let made = Tables.roles.reduce(into: [vector_picture_role: Pass.Plan.Resource]()) { made, role in made[role] = results?[role] }
        switch results?[vector_picture_role.counts]?.buffer {
        case let found?:
            return try await prepare(drawing, keeping: made, counts: found.rows(of: UInt32.self), on: ring, using: library)
        case nil: return Tables(kept: held.merging(made) { _, made in made }, counts: counts)
        }
    }

    private func plan(
        over tables: Tables, writing results: [vector_picture_role: Pass.Plan.Resource] = [:], blending: Bool = false, asking query: vector_query = vector_query(), at points: [SIMD2<Float>] = [],
        using library: PipelineLibrary
    ) -> Pass.Plan {
        let records = views.map { view in view.record(in: drawing) }
        let asked: [vector_picture_role: Pass.Plan.Resource?] = points.isEmpty ? [:] : [.points: .array(points)]
        let reading = asked.merging(tables.kept.mapValues(Optional.some)) { point, _ in point }
        return Pass.Plan(reading: reading, writing: results, making: points.isEmpty ? [] : [.hits], library: .pipeline(library)) {
            [block = drawing.block, counts = tables.counts, memory] request, storage, size, refusal in
            block.withUnsafeBytes { block in
                records.withUnsafeBufferPointer { views in
                    counts.withUnsafeBytes { counts in
                        var viewing = unsafe vector_viewing(
                            drawing: block.baseAddress.unsafelyUnwrapped, views: views.baseAddress.unsafelyUnwrapped, view_count: views.count, counts: counts.isEmpty ? nil : counts.baseAddress, counts_size: counts.count,
                            scratch: memory ?? 0, blended: blending ? 1 : 0, reserved: 0, query: query)
                        return unsafe vector_picture_plan(&viewing, request, storage, size, refusal)
                    }
                }
            }
        }
    }

    // --- [DRAWING]

    public struct Prepared: Sendable {
        private let scene: VectorScene
        let tables: Tables
        private let library: PipelineLibrary

        fileprivate init(scene: VectorScene, tables: Tables, library: PipelineLibrary) {
            self.scene = scene
            self.tables = tables
            self.library = library
        }

        public func passes(into results: [vector_picture_role: any MTLTexture], blending: Bool = false) throws(RenderingError) -> [Pass] {
            _ = try results.values.map { target throws(RenderingError) in try RenderingError.requireDisjoint(scene.drawing.images, from: target) }
            func pass(blending: Bool) -> Pass { .plan(scene.plan(over: tables, writing: results.mapValues { target in .texture(target) }, blending: blending, using: library)) }
            return switch (blending, results.count == 1 ? results[.color] : nil) {
            case (true, let target?) where target.allows(.renderTarget): [pass(blending: true)]
            case (false, _) where results.values.allSatisfy { target in target.allows(.shaderWrite) }: [pass(blending: false)]
            case (false, let target?) where target.allows(.renderTarget) && scene.fills(target): [.render(into: target, clear: scene.background, label: "VectorBackground"), pass(blending: true)]
            default: throw .unmet(.textureUsage(blending ? .renderTarget : .shaderWrite))
            }
        }

        public func hits(at points: [SIMD2<Float>], within reach: Float = 0, upTo count: Int = 1, in view: Int = 0, on ring: FrameRing) async throws(RenderingError) -> [[vector_hit]] {
            let query = vector_query(view: UInt32(clamping: view), point_count: UInt32(clamping: points.count), hit_count: UInt32(clamping: count), reach: reach)
            let results = try await points.isEmpty ? nil : scene.plan(over: tables, asking: query, at: points, using: library).run(label: "VectorQuery", on: ring)
            let found = results?[vector_picture_role.hits]?.buffer?.rows(of: vector_hit.self) ?? []
            return found.chunks(ofCount: max(count, 1)).map { hits in Array(hits.prefix { hit in hit.copy != UInt32(vector_shape.absent_index) }) }
        }
    }

    private var background: MTLClearColor {
        let color = SIMD4<Double>(views[0].background)
        return MTLClearColorMake(color.x * color.w, color.y * color.w, color.z * color.w, color.w)
    }

    private func fills(_ target: any MTLTexture) -> Bool {
        let extent = SIMD2<UInt32>(UInt32(target.width), UInt32(target.height))
        return views.count == 1 && views[0].place == .zero && views[0].extent == extent
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLBuffer {
    package func rows<Row: BitwiseCopyable>(of _: Row.Type) -> [Row] { unsafe Array(UnsafeRawBufferPointer(start: contents(), count: length).bindMemory(to: Row.self)) }
}

extension Pass.Plan {
    package func run(label: String, on ring: FrameRing) async throws(RenderingError) -> Results? {
        var results: Results?
        _ = try await ring.submit(label: label) { graph throws(RenderingError) in results = try graph.encode(self) }.completion()
        return results
    }
}

extension MTLTexture { fileprivate func allows(_ stated: MTLTextureUsage) -> Bool { usage.isEmpty || usage.contains(stated) } }

extension Pass {
    public static func vector(_ scene: VectorScene, into results: [vector_picture_role: any MTLTexture], blending: Bool = false) -> Self {
        .awaiting { renderer, ring async throws(RenderingError) in
            try await scene.prepared(on: ring, using: renderer.pipelineLibrary(bundle: VectorScene.shaders)).passes(into: results, blending: blending)
        }
    }

    public static func vector(_ scene: VectorScene, into target: any MTLTexture, blending: Bool = false) -> Self { vector(scene, into: [(scene.drawing.inks == 0 ? .color : .inks): target], blending: blending) }
}
