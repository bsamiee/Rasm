internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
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
            let velocity: SIMD2<Float>
            let spin: Float
            let delay: Float
        }

        fileprivate let settings: ShardTransition
        fileprivate let device: any MTLDevice
        fileprivate let pieces: [Piece]

        public func encode(_ pair: TransitionPair, into graph: inout PassGraph) throws(RenderingError) {
            let (source, destination, output) = (pair.source, pair.destination, pair.output)
            let device = graph.commandQueue.device
            try RenderingError.require(self.device === device, .sameDevice)
            let extent = SIMD2(Float(output.width), Float(output.height))
            let tile = Int(TransitionLimit.tile.rawValue)
            let tiles = MTLSize(width: (output.width + tile - 1) / tile, height: (output.height + tile - 1) / tile, depth: 1)
            let scale = extent / min(extent.x, extent.y)
            let formed = pieces.prefix(Int(TransitionLimit.shards.rawValue)).map { piece in settings.shard(piece, scale: scale, side: min(extent.x, extent.y)) }
            let padding = repeatElement((shard: Shard(), pose: ShardPose()), count: Int(TransitionLimit.shards.rawValue) - formed.count)
            let shards = try device.buffer(copying: (formed + padding).map(\.shard).span)
            let poses = try device.buffer(copying: (formed + padding).map(\.pose).span)
            let moved = try device.buffer(of: ShardPose.self, count: Int(TransitionLimit.shards.rawValue))
            let listed = try device.buffer(of: UInt32.self, count: tiles.width * tiles.height * Int(TransitionLimit.shards.rawValue) / 16)
            [shards, poses, moved, listed].forEach { graph.residency.retain($0) }
            let record = Pass.Argument.value(settings.record(frame: pair.frame, side: min(extent.x, extent.y), context: pair.context))
            try EffectLibrary.encode(
                [
                    EffectLibrary.pass(
                        "fracture_step", buffers: [.buffer(moved), .buffer(poses), record, .buffer(shards), .value(UInt32.zero)],
                        grid: .threads(MTLSize(width: Int(TransitionLimit.shards.rawValue), height: 1, depth: 1))),
                    EffectLibrary.pass("fracture_tiles", buffers: [.buffer(listed), .buffer(moved), record, .buffer(shards), .value(extent)], grid: .threads(tiles)),
                    transitionPass("shatter", from: [source, destination, nil, nil, nil], into: output, buffers: [record, .buffer(shards), .buffer(moved), .buffer(listed)])
                ], into: &graph)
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

    public init(
        count: Int = 48, impact: UnitPoint = .center, spin: Angle = .degrees(105), gravity: CGFloat = 360, spread: CGFloat = 170, edge: Color = .white.opacity(0.4), seed: UInt32 = 1,
        density: Varying = 1, evenness: Double = 0.25, concentration: Double = 0.58, fade: ClosedRange<CGFloat> = 0.65...1, tilt: Float = 0.7, rimWidth: CGFloat = 1.75, glint: Float = 0.28,
        reveal: CGFloat = 0.12, ambient: Float = 0.65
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
    }

    @concurrent public func prepare(on device: any MTLDevice, image: (any MTLTexture)? = nil, context: EffectContext = EffectContext(destination: .sRGB)) async throws(RenderingError) -> Prepared {
        try RenderingError.require(!pieces.readsPicture && !pieces.needsLight || image != nil, .requiredInput)
        let points = try device.buffer(of: SIMD4<Float>.self, count: count, options: .storageModeShared)
        let encoding = image.map { context.destination.stored(in: $0.pixelFormat).displayEncoding } ?? DisplayEncoding.srgb
        let placement = EffectLibrary.pass(
            "shard_sites", textures: [image], buffers: [.buffer(points), .value(pieces.record(at: context.time)), .value(encoding)], grid: .threads(MTLSize(width: count, height: 1, depth: 1)))
        let renderer = try Renderer.shared(for: device)
        _ = try await renderer.run([placement], bundle: EffectLibrary.bundle)
        let draws = (0..<count).map { index in unsafe UnsafeRawPointer(points.contents()).load(fromByteOffset: index * MemoryLayout<SIMD4<Float>>.stride, as: SIMD4<Float>.self) }.filter { $0.x >= 0 }
        try RenderingError.require(!draws.isEmpty, .parameters)
        return Prepared(settings: self, device: device, pieces: broken(draws))
    }

    private func record(frame: EffectsLayout.TransitionFrame, side: Float, context: EffectContext) -> ShatterTransition {
        let positive = { (value: Float) in value.isFinite ? max(0, value) : 0 }
        let lamp = MaterialLighting.Light.key.record(in: context)
        var record = ShatterTransition()
        record.frame = frame
        record.light = TransitionLight(direction: lamp.direction, color: lamp.color * positive(glint), ambient: transitionProgress(CGFloat(ambient)), roughness: 0.2, ior: 1.5, shadow: 0)
        record.edge = context.resolveLinearSRGB(edge)
        record.impact = SIMD2(transitionProgress(impact.x), transitionProgress(impact.y))
        record.rupture = Self.crackPace * simd_length(simd_max(record.impact, 1 - record.impact))
        record.side = side
        record.bevel = positive(Float(rimWidth))
        record.clearing = 1 - transitionProgress(fade.lowerBound)
        record.reveal = transitionProgress(reveal)
        record.steps = 1
        return record
    }

    private func broken(_ draws: [SIMD4<Float>]) -> [Prepared.Piece] {
        let center = SIMD2(Double(transitionProgress(impact.x)), Double(transitionProgress(impact.y)))
        let sites = draws.map { point in
            let ray = SIMD2(Double(point.x), Double(point.y)) - center
            return center + ray * (1 - concentration * (1 - min(1, hypot(ray.x, ray.y))))
        }
        let boundary: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)]
        return sites.enumerated().flatMap { index, site in
            let polygon = sites.enumerated().reduce(boundary) { held, candidate in candidate.offset == index ? held : Self.clip(held, on: site, awayFrom: candidate.element) }
            let travel = site - center
            let distance = hypot(travel.x, travel.y)
            let velocity = SIMD2<Float>(travel / max(0.025, distance) * (0.48 + 0.78 * Double(draws[index].z))) + SIMD2<Float>(0, -0.56)
            let delay = Float(min(0.55, distance * Double(Self.crackPace) + 0.04 * Double(draws[index].w)))
            let corners = Int(TransitionLimit.corners.rawValue)
            return stride(from: 1, to: max(polygon.count - 1, 1), by: corners - 2).map { start in
                let outline = polygon.prefix(1) + polygon.dropFirst(start).prefix(corners - 1)
                return Prepared.Piece(outline: outline.map(SIMD2<Float>.init), velocity: velocity, spin: 2 * draws[index].w - 1, delay: delay)
            }
        }
    }

    private func shard(_ piece: Prepared.Piece, scale: SIMD2<Float>, side: Float) -> (shard: Shard, pose: ShardPose) {
        let corners: [SIMD2<Float>] = piece.outline.map { (point: SIMD2<Float>) -> SIMD2<Float> in (point - 0.5) * scale }
        let sum: SIMD2<Float> = corners.reduce(.zero) { (total: SIMD2<Float>, corner: SIMD2<Float>) -> SIMD2<Float> in total + corner }
        let home: SIMD2<Float> = sum / Float(corners.count)
        let left: Float = 1 - piece.delay
        let angle = Float(spin.radians)
        let turn: Float = piece.spin * (angle.isFinite ? angle : 0) / left
        let velocity: SIMD2<Float> = piece.velocity * (Float(max(0, spread)) / (side * left))
        let weight = Float(gravity)
        let pull: Float = weight.isFinite ? max(0, weight) : 0
        var shard = Shard()
        let outline = Data(elements: corners.map { (corner: SIMD2<Float>) -> SIMD2<Float> in corner - home })
        unsafe withUnsafeMutableBytes(of: &shard.outline) { bytes in unsafe bytes.copyBytes(from: outline) }
        shard.home = home
        shard.radius = corners.map { (corner: SIMD2<Float>) -> Float in simd_distance(corner, home) }.max() ?? 0
        shard.release = piece.delay
        shard.fall = 2 * pull / (side * left * left)
        shard.corners = UInt32(corners.count)
        var pose = ShardPose()
        pose.position = PackedFloat3(x: home.x, y: home.y, z: 0)
        pose.velocity = PackedFloat3(x: velocity.x, y: velocity.y, z: 0)
        pose.spin = PackedFloat3(x: 0, y: max(0, tilt) * turn, z: turn)
        pose.attitude = SIMD4(0, 0, 0, 1)
        return (shard, pose)
    }

    private static func clip(_ vertices: [SIMD2<Double>], on site: SIMD2<Double>, awayFrom neighbor: SIMD2<Double>) -> [SIMD2<Double>] {
        let normal = neighbor - site
        let center = (site + neighbor) / 2
        let distances = chain(vertices, vertices.prefix(1)).lazy.map { point in (point, simd_dot(point - center, normal)) }
        return distances.adjacentPairs().flatMap { first, second -> [SIMD2<Double>] in
            let (start, a) = first
            let (end, b) = second
            let crossing = (a <= 0) != (b <= 0) ? start + (end - start) * (a / (a - b)) : nil
            return [crossing, b <= 0 ? end : nil].compactMap(\.self)
        }
    }
}
