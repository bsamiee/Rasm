internal import Concurrency
internal import Containers
internal import EffectsLayout
internal import Encoding
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PictureParticles: RenderedTransition, Equatable {
    public enum Order: Equatable, Sendable {
        case position
        case light
    }

    @MemberwiseInit(.public) public struct Pair: Equatable, Sendable {
        public var from: UnitPoint?
        public var to: UnitPoint?
    }

    public enum Pairing: Equatable, Sendable {
        case place
        case covered(by: Order, above: Double = 0)
        case sorted(Sorted)
        case points([Pair])
    }

    public struct Sorted: Equatable, Sendable {
        fileprivate let keys: any MTLBuffer
        fileprivate let counts: any MTLBuffer
        fileprivate let pieces: effect_pieces
        fileprivate let pictures: [(texture: any MTLTexture, pixels: shading_color_pixel)]

        public static func == (left: Self, right: Self) -> Bool { left.keys === right.keys }

        fileprivate func serves(_ next: effect_pieces, of sources: [(texture: any MTLTexture, pixels: shading_color_pixel)]) -> Bool {
            let shape = (next.extent, next.across, next.down, next.second_across, next.second_down, next.slots)
            return shape == (pieces.extent, pieces.across, pieces.down, pieces.second_across, pieces.second_down, pieces.slots)
                && pictures.elementsEqual(sources) { held, source in held.texture === source.texture && held.pixels.encoding == source.pixels.encoding && held.pixels.alpha == source.pixels.alpha }
        }
    }

    public var spacing: EffectLength = .share(1.0 / 128)
    public var radius: EffectLength = .share(1.0 / 384)
    public var pairing: Pairing = .place
    public var shrink: Double = 0.3
    public var softness: Double = 0.28
    public var turbulence: EffectLength = .share(0.05)
    public var swirls: Double = 0.12
    public var covers: Bool = true
    public var seed: UInt32 = 0

    private var points: [SIMD4<Float>] {
        switch pairing {
        case .points(let pairs): pairs.map { pair in SIMD4(lowHalf: pair.from?.vector ?? SIMD2(repeating: -1), highHalf: pair.to?.vector ?? SIMD2(repeating: -1)) }
        case .place, .covered, .sorted: []
        }
    }

    // --- [DRAWING]

    public func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) {
        switch pair.destination {
        case let arriving? where pair.stage.changes: try encode([(pair.source, pair.pixels.source), (arriving, pair.pixels.destination)], as: pair, into: &graph)
        case .some, nil: try PictureTransition<FlatGeometry>.crossfade.encode(pair, into: &graph)
        }
    }

    private func encode(_ pictures: [(texture: any MTLTexture, pixels: shading_color_pixel)], as pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) {
        var pieces = try pieces(of: pictures.map(\.texture), over: pair.output.extent, in: pair.stage.frame)
        pieces.progress = Float(pair.stage.progress)
        let device = pair.output.device
        let limit = device.maxBufferLength / MemoryLayout<effect_sprite>.stride
        try RenderingError.require(Int(pieces.slots) <= limit, .capacity(Int(pieces.slots), limit: limit))
        let lit = try graph.pieces(lighting: pictures)
        let sorted: Sorted? =
            switch pairing {
            case .place, .points: nil
            case .sorted(let sorted) where sorted.serves(pieces, of: pictures): sorted
            case .sorted: throw .unmet(.parameters)
            case .covered: try Self.sorted(pictures, lit: lit, as: pieces, into: &graph)
            }
        let sprites = try graph.buffer(of: effect_sprite.self, count: Int(pieces.slots), label: "Effects.Pieces")
        let all = Pass.Grid.threads(MTLSize(width: Int(pieces.slots), height: 1, depth: 1))
        let grid =
            try sorted.map { sorted throws(RenderingError) in
                let offset = try RenderingError.require(MemoryLayout<effect_piece_counts>.offset(of: \.dispatch), or: .unavailable(.plan))
                return Pass.Grid.indirect(arguments: sorted.counts, offset: offset)
            } ?? all
        let points = points
        let place = EffectLibrary.pass(
            "effect_pieces_place", textures: lit,
            buffers: [
                .buffer(sprites), .value(pieces), sorted.map { sorted in Pass.Argument.buffer(sorted.keys) } ?? .array([SIMD2<UInt32>.zero]),
                sorted.map { sorted in Pass.Argument.buffer(sorted.counts) } ?? .value(effect_piece_counts()), .array(points.isEmpty ? [SIMD4<Float>.zero] : points)
            ], grid: grid)
        try EffectLibrary.encode([place], into: &graph, label: "Effects.Pieces")
        let picture = try graph.effectTexture(like: pair.output, format: .rgba16Float, label: "Effects.Pieces.Picture")
        try graph.draw(sprites: .buffer(sprites), count: sorted.map { sorted in .buffer(sorted.counts) }, capacity: pieces.slots, covers: covers, into: picture, view: .flat(over: picture))
        try graph.transferEffect(picture, into: pair.output, from: shading_color_pixel(), to: pair.pixels.output)
    }

    // --- [PAIRS]

    @concurrent public func sorting(
        _ source: any MTLTexture, to target: any MTLTexture, over extent: SIMD2<Int>, pixels: (source: shading_color_pixel?, destination: shading_color_pixel?) = (nil, nil), in frame: EffectFrame,
        on ring: FrameRing, after producers: [GPUSubmission] = []
    ) async throws(RenderingError) -> Self {
        switch pairing {
        case .place, .points:
            try await producers.concurrentForEach(maxConcurrent: max(producers.count, 1)) { producer async throws(RenderingError) in _ = try await producer.completion() }
            return self
        case .covered, .sorted: break
        }
        let pictures: [(texture: any MTLTexture, pixels: shading_color_pixel)] = [
            (source, .stated(pixels.source, in: source.pixelFormat)), (target, .stated(pixels.destination, in: target.pixelFormat))
        ]
        let keys = try Self.keys(
            for: pieces(of: pictures.map(\.texture), over: extent, in: frame), of: pictures,
            by: { count throws(RenderingError) in try ring.device.buffer(of: UInt8.self, count: count, options: .storageModePrivate, label: "Effects.Pieces.Keys") })
        let ticket = try await ring.submit(label: "Effects.Pieces.Sort", after: producers) { graph throws(RenderingError) in try Self.sort(graph.pieces(lighting: pictures), into: keys, in: &graph) }
        _ = try await ticket.completion()
        return with { sorted in sorted.pairing = .sorted(keys) }
    }

    private static func keys(
        for pieces: effect_pieces, of pictures: [(texture: any MTLTexture, pixels: shading_color_pixel)], by allocating: (Int) throws(RenderingError) -> any MTLBuffer
    ) throws(RenderingError) -> Sorted {
        let bytes = pictures.count * Int(pieces.slots) * MemoryLayout<SIMD2<UInt32>>.stride
        return Sorted(keys: try allocating(bytes), counts: try allocating(MemoryLayout<effect_piece_counts>.stride), pieces: pieces, pictures: pictures)
    }

    private static func sorted(
        _ pictures: [(texture: any MTLTexture, pixels: shading_color_pixel)], lit: [any MTLTexture], as pieces: effect_pieces, into graph: inout PassGraph
    ) throws(RenderingError) -> Sorted {
        let keys = try keys(for: pieces, of: pictures) { count throws(RenderingError) in try graph.buffer(of: UInt8.self, count: count, label: "Effects.Pieces.Keys") }
        try sort(lit, into: keys, in: &graph)
        return keys
    }

    private static func sort(_ pictures: [any MTLTexture], into sorted: Sorted, in graph: inout PassGraph) throws(RenderingError) {
        let slots = Int(sorted.pieces.slots)
        let pipeline = try EffectLibrary.computePipeline("effect_pieces_place", renderer: graph.renderer)
        let group = try Pass.Grid.threads(MTLSize(width: slots, height: 1, depth: 1)).threadsPerThreadgroup(of: pipeline)
        let keyed = EffectLibrary.pass(
            "effect_piece_keys", textures: pictures, buffers: [.buffer(sorted.keys), .value(sorted.pieces)], grid: .threads(MTLSize(width: pictures.count * slots, height: 1, depth: 1)))
        let counted = EffectLibrary.pass(
            "effect_piece_count", buffers: [.buffer(sorted.keys), .value(sorted.pieces), .value(UInt32(group.width)), .buffer(sorted.counts)], grid: .threads(MTLSize(width: 1, height: 1, depth: 1)))
        let starts = pictures.indices.map { index in index * slots * MemoryLayout<SIMD2<UInt32>>.stride }
        let ordered = try sorted.keys.sortPairs(at: starts, count: slots, descending: true)
        try EffectLibrary.encode([keyed] + ordered + [counted], into: &graph, label: "Effects.Pieces.Sort")
    }

    private func pieces(of pictures: [any MTLTexture], over extent: SIMD2<Int>, in frame: EffectFrame) throws(RenderingError) -> effect_pieces {
        let pixel = Double(frame.pixelSpan)
        let spacing = (frame.points(spacing) / pixel).rounded()
        try RenderingError.require(extent.min() > 0 && extent.max() <= Int(Int32.max) && spacing.isFinite && pixel > 0, .parameters)
        let pixels = SIMD2<Float>(extent)
        let step = Int(min(Double(extent.max()), max(1, spacing)))
        let frames = pictures.map { picture in
            let size = SIMD2<Float>(picture.extent)
            let placed = size * min(pixels.x / size.x, pixels.y / size.y)
            return SIMD4(lowHalf: (pixels - placed) / 2, highHalf: placed)
        }
        let (kind, above, pairs): (effect_piece_pairing, Double, Int?) =
            switch pairing {
            case .place: (.place, 0, nil)
            case .covered(let order, let above): (order == .light ? .light : .position, above, nil)
            case .sorted(let sorted): (sorted.pieces.pairing, Double(sorted.pieces.least_alpha), nil)
            case .points(let pairs): (.points, 0, pairs.count)
            }
        let lattices = frames.map { frame in
            let sides = kind == .place ? extent : SIMD2(min(extent.x, Int(frame.z.rounded(.up))), min(extent.y, Int(frame.w.rounded(.up))))
            return SIMD2(UInt32((sides.x - 1) / step + 1), UInt32((sides.y - 1) / step + 1))
        }
        let slots = pairs ?? lattices.lazy.map { lattice in Int(lattice.x) * Int(lattice.y) }.max() ?? 0
        try RenderingError.require(slots > 0 && slots <= Int(UInt32.max) / pictures.count, .parameters)
        return effect_pieces(
            first: frames[0], second: frames[1], extent: pixels, across: lattices[0].x, down: lattices[0].y, second_across: lattices[1].x, second_down: lattices[1].y, slots: UInt32(slots),
            pairing: kind, progress: 0, radius: Float(frame.points(radius) / pixel), shrink: Float(shrink), softness: Float(softness), excursion: Float(frame.points(turbulence) / pixel),
            swirls: Float(swirls), least_alpha: Float(above), covers: covers ? 1 : 0, seed: seed
        ).held
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PassGraph {
    fileprivate mutating func pieces(lighting pictures: [(texture: any MTLTexture, pixels: shading_color_pixel)]) throws(RenderingError) -> [any MTLTexture] {
        try pictures.map { picture throws(RenderingError) in
            let texture = picture.texture
            let source = try texture.allows(.shaderRead) ? texture : cut(texture, to: MTLRegionMake2D(0, 0, texture.width, texture.height))
            return try sampled(source, from: picture.pixels, to: shading_color_pixel())
        }
    }
}
