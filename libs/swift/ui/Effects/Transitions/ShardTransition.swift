internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Imaging
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ShardTransition: Equatable, Sendable {
    public struct Prepared: RenderedTransition {
        fileprivate struct Piece: Sendable {
            let outline: [SIMD2<Float>]
            let center: SIMD2<Float>
            let velocity: SIMD2<Float>
            let spin: Float
            let delay: Float
            let rim: UInt32
        }

        fileprivate let settings: ShardTransition
        fileprivate let device: any MTLDevice
        fileprivate let pieces: [Piece]

        public func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) {
            try RenderingError.require(device === graph.commandQueue.device, .sameDevice)
            switch (pair.stage.changes, pieces.isEmpty) {
            case (true, false): try shatter(pair, into: &graph)
            case (false, _), (_, true): try PictureTransition<FlatGeometry>.crossfade.encode(pair, into: &graph)
            }
        }

        private func shatter(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) {
            let overlaps = [pair.source, pair.destination].compactMap(\.self).contains { image in StorageIdentity.overlaps(image, pair.output) }
            let output = try overlaps ? graph.effectTexture(like: pair.output, label: "Shatter.Picture") : pair.output
            let extent = SIMD2(Float(output.width), Float(output.height))
            let tile = Int(effect_transition_limit.tile.rawValue)
            let formed = pieces.map { piece in settings.shard(piece, scale: extent / extent.min(), side: Float(pair.stage.extent.min())) }
            let scene = settings.scene(of: pair)
            let records: [Pass.Argument] = [.value(scene), .value(settings.record(count: formed.count))]
            let words = (formed.count + UInt32.bitWidth - 1) / UInt32.bitWidth
            let tiles = MTLSize(width: (output.width + tile - 1) / tile, height: (output.height + tile - 1) / tile, depth: words)
            let piecesGrid = Pass.Grid.threads(MTLSize(width: formed.count, height: 1, depth: 1))
            let shards = try device.buffer(copying: formed.map(\.shard).span)
            let poses = try device.buffer(copying: formed.map(\.pose).span)
            let moved = try device.buffer(of: effect_transition_shard_pose.self, count: formed.count)
            let geometry = try device.buffer(of: effect_transition_shard_geometry.self, count: formed.count)
            let listed = try device.buffer(of: UInt32.self, count: tiles.width * tiles.height * words * (scene.light.shadow > 0 ? 2 : 1))
            [shards, poses, moved, geometry, listed].forEach { graph.residency.retain($0) }
            let step = EffectLibrary.pass("effect_shatter_step", buffers: [.buffer(moved), .buffer(poses), .buffer(shards)] + records + [.value(UInt32.zero)], grid: piecesGrid)
            let bounds = EffectLibrary.pass("effect_shatter_geometry", buffers: [.buffer(geometry), .buffer(moved), .buffer(shards)] + records + [.value(extent)], grid: piecesGrid)
            let bin = EffectLibrary.pass("effect_shatter_tiles", buffers: [.buffer(listed), .buffer(geometry)] + records + [.value(extent)], grid: .threads(tiles))
            let bindings = Pass.bindings([output, pair.source, pair.destination], buffers: [.buffer(shards), .buffer(moved), .buffer(listed), .buffer(geometry)] + records)
            let scratch = formed.count * MemoryLayout<effect_transition_shard_layer>.stride
            let draw = Pass(
                "effect_shatter_picture", bindings: bindings.merging([.threadgroupMemory(0): .threadgroupMemory(scratch)]) { _, length in length }, library: .bundle(EffectLibrary.bundle),
                constants: [0: .bool(!device.supports32BitFloatFiltering)], grid: .cooperative(MTLSize(width: output.width, height: output.height, depth: 1), simdgroups: 1))
            try EffectLibrary.encode([step, bounds, bin, draw], into: &graph)
            try graph.encode(overlaps ? ImagePresentation.copy(output, into: pair.output) : [])
        }
    }

    private static let crackPace: Float = 0.4

    public let count: Int
    public let impact: UnitPoint
    public let spin: Angle
    public let gravity: CGFloat
    public let spread: CGFloat
    public let edge: Color
    public let pieces: Scatter
    public let concentration: Double
    public let fade: ClosedRange<CGFloat>
    public let tilt: Float
    public let rimWidth: CGFloat
    public let glint: Float
    public let reveal: CGFloat
    public let ambient: Float
    public let shutter: imaging_shutter
    public let shadow: Float

    public init(
        count: Int = 48, impact: UnitPoint = .center, spin: Angle = .degrees(105), gravity: CGFloat = 360, spread: CGFloat = 170, edge: Color = .white.opacity(0.4), seed: UInt32 = 1,
        density: Varying = 1, evenness: Double = 0.25, concentration: Double = 0.58, fade: ClosedRange<CGFloat> = 0.65...1, tilt: Float = 0.7, rimWidth: CGFloat = 1.75, glint: Float = 0.28,
        reveal: CGFloat = 0.12, ambient: Float = 0.65, shutter: imaging_shutter = .init(), shadow: Float = 0
    ) {
        self.count = min(max(2, count), 256)
        self.impact = impact
        self.spin = spin
        self.gravity = gravity
        self.spread = spread
        self.edge = edge
        let cell = 1 / Double(ceil(sqrt(Double(self.count))))
        self.pieces = Scatter(spacing: cell, size: Varying(cell), density: density, evenness: evenness, seed: seed)
        self.concentration = min(max(0, concentration), 1)
        self.fade = fade
        self.tilt = tilt
        self.rimWidth = rimWidth
        self.glint = glint
        self.reveal = reveal
        self.ambient = ambient
        self.shutter = shutter
        self.shadow = shadow
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        identical(lhs.shutter, rhs.shutter) && (lhs.count, lhs.impact, lhs.spin, lhs.gravity, lhs.spread, lhs.edge) == (rhs.count, rhs.impact, rhs.spin, rhs.gravity, rhs.spread, rhs.edge)
            && (lhs.pieces, lhs.concentration, lhs.fade, lhs.tilt, lhs.rimWidth, lhs.glint) == (rhs.pieces, rhs.concentration, rhs.fade, rhs.tilt, rhs.rimWidth, rhs.glint)
            && (lhs.reveal, lhs.ambient, lhs.shadow) == (rhs.reveal, rhs.ambient, rhs.shadow)
    }

    @concurrent public func prepare(on device: any MTLDevice, image: (any MTLTexture)? = nil, context: EffectContext = EffectContext(destination: .sRGB)) async throws(RenderingError) -> Prepared {
        try RenderingError.require(!pieces.readsPicture && !pieces.needsLight || image != nil, .requiredInput)
        let points = try device.buffer(of: SIMD4<Float>.self, count: count, options: .storageModeShared)
        let encoding = image.map { context.destination.stored(in: $0.pixelFormat).displayEncoding } ?? shading_color_encoding(primaries: .rec709, transfer: .srgb)
        let placement = EffectLibrary.pass(
            "shard_sites", textures: [image], buffers: [.buffer(points), .value(pieces.record(at: context.time)), .value(encoding), .value(UInt32(count))],
            grid: .threads(MTLSize(width: count, height: 1, depth: 1)))
        let renderer = try Renderer.shared(for: device)
        _ = try await renderer.run([placement], bundle: EffectLibrary.bundle)
        let draws = (0..<count).map { index in unsafe UnsafeRawPointer(points.contents()).load(fromByteOffset: index * MemoryLayout<SIMD4<Float>>.stride, as: SIMD4<Float>.self) }.filter { $0.x >= 0 }
            .uniqued(on: \.lowHalf)
        return Prepared(settings: self, device: device, pieces: broken(draws))
    }

    fileprivate func scene(of pair: TransitionPair) -> effect_transition_scene {
        let (frame, context) = (pair.stage.frame, pair.stage.frame.context)
        let positive = { (value: Float) in value.isFinite ? max(0, value) : 0 }
        let lamp = MaterialLighting.Light.key.record(in: context)
        var scene = effect_transition_scene()
        (scene.frame.source, scene.frame.destination, scene.frame.output) = pair.pixels
        (scene.frame.taps, scene.frame.seed, scene.frame.index) = (UInt32(frame.reads()), pieces.seed, pair.stage.frameNumber)
        (scene.timing.progress, scene.timing.rate) = (Float(pair.stage.progress), Float(pair.stage.rate ?? 1))
        (scene.timing.shutter, scene.timing.seconds) = (shutter, 1)
        scene.camera.dissolve.leaving = SIMD2(transitionProgress(fade.lowerBound), transitionProgress(fade.upperBound))
        scene.camera.dissolve.arriving = SIMD2(0, transitionProgress(reveal))
        (scene.stock.edge, scene.stock.roughness, scene.stock.ior) = (context.resolveLinearSRGB(edge), 0.2, 1.5)
        scene.stock.bevel = positive(Float(rimWidth)) / Float(pair.stage.extent.min())
        (scene.light.direction, scene.light.color) = (lamp.direction, lamp.color * positive(glint))
        (scene.light.ambient, scene.light.shadow) = (transitionProgress(CGFloat(ambient)), transitionProgress(CGFloat(shadow)))
        return scene
    }

    fileprivate func record(count: Int) -> effect_transition_shatter {
        var record = effect_transition_shatter()
        record.impact = SIMD2(transitionProgress(impact.x), transitionProgress(impact.y))
        record.rupture = Self.crackPace * simd_length(simd_max(record.impact, 1 - record.impact))
        (record.steps, record.shards) = (1, UInt32(count))
        return record
    }

    private func broken(_ draws: [SIMD4<Float>]) -> [Prepared.Piece] {
        let center = SIMD2(Double(transitionProgress(impact.x)), Double(transitionProgress(impact.y)))
        let sites = draws.map { point in
            let ray = SIMD2<Double>(point.lowHalf) - center
            return center + ray * (1 - concentration * (1 - min(1, hypot(ray.x, ray.y))))
        }
        let boundary: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)]
        return sites.enumerated().flatMap { index, site in
            let polygon = sites.enumerated().reduce(boundary) { held, candidate in candidate.offset == index ? held : Self.clip(held, on: site, awayFrom: candidate.element) }
            let moments = chain(polygon, polygon.prefix(1)).adjacentPairs().reduce(SIMD3<Double>.zero) { total, edge in
                let (start, end) = edge
                let weight = simd_cross(start, end).z
                return total + SIMD3((start + end) * weight, 3 * weight)
            }
            let pivot = SIMD2<Float>(moments.z > 0 ? SIMD2(moments.x, moments.y) / moments.z : site)
            let travel = site - center
            let distance = hypot(travel.x, travel.y)
            let velocity = SIMD2<Float>(travel / max(0.025, distance) * (0.48 + 0.78 * Double(draws[index].z))) + SIMD2<Float>(0, -0.56)
            let delay = Float(min(0.55, distance * Double(Self.crackPace) + 0.04 * Double(draws[index].w)))
            let corners = Int(effect_transition_limit.corners.rawValue)
            return stride(from: 1, to: max(polygon.count - 1, 1), by: corners - 2).map { start in
                let outline = polygon.prefix(1) + polygon.dropFirst(start).prefix(corners - 1)
                let last = UInt32(1) << (outline.count - 1)
                let rim = (last - (start == 1 ? 1 : 2)) + (start + outline.count - 1 == polygon.count ? last : 0)
                return Prepared.Piece(outline: outline.map(SIMD2<Float>.init), center: pivot, velocity: velocity, spin: 2 * draws[index].w - 1, delay: delay, rim: rim)
            }
        }
    }

    private func shard(_ piece: Prepared.Piece, scale: SIMD2<Float>, side: Float) -> (shard: effect_transition_shard, pose: effect_transition_shard_pose) {
        let home = (piece.center - 0.5) * scale
        let outline = piece.outline.map { point in (point - 0.5) * scale - home }
        let left: Float = 1 - piece.delay
        let angle = Float(spin.radians)
        let turn: Float = piece.spin * (angle.isFinite ? angle : 0) / left
        let velocity: SIMD2<Float> = piece.velocity * (Float(max(0, spread)) / (side * left))
        let weight = Float(gravity)
        let pull: Float = weight.isFinite ? max(0, weight) : 0
        var shard = effect_transition_shard()
        withUnsafeMutableBytes(of: &shard.outline) { bytes in outline.withUnsafeBytes { source in unsafe bytes.copyMemory(from: source) } }
        shard.home = home
        shard.radius = outline.lazy.map { simd_length($0) }.max() ?? 0
        shard.release = piece.delay
        shard.fall = 2 * pull / (side * left * left)
        shard.corners = UInt32(outline.count)
        shard.rim = piece.rim
        let pose = effect_transition_shard_pose(position: .init(SIMD3(home, 0)), velocity: .init(SIMD3(velocity, 0)), spin: .init(x: 0, y: max(0, tilt) * turn, z: turn), attitude: SIMD4(0, 0, 0, 1))
        return (shard, pose)
    }

    private static func clip(_ vertices: [SIMD2<Double>], on site: SIMD2<Double>, awayFrom neighbor: SIMD2<Double>) -> [SIMD2<Double>] {
        let normal = neighbor - site
        let center = (site + neighbor) / 2
        let distances = chain(vertices, vertices.prefix(1)).map { point in (point: point, distance: simd_dot(point - center, normal)) }
        return distances.adjacentPairs().flatMap { first, second -> [SIMD2<Double>] in
            let (a, b) = (first.distance, second.distance)
            let crossing = { first.point + (second.point - first.point) * (a / (a - b)) }
            switch (a, b) {
            case (..<0, _) where b > 0: return [crossing()]
            case (_, ..<0) where a > 0: return [crossing(), second.point]
            case (_, ...0): return [second.point]
            default: return []
            }
        }
    }
}
