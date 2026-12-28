public import CoreGraphics
internal import Encoding
internal import MemberwiseInit
internal import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Octaves: Hashable, Sendable {
    public var detail: Float = 2
    public var roughness: Float = 0.5
    public var lacunarity: Float = 2
    public var damping: Float = 0
    public var advection: Float = 0
    public var turn: Angle = .zero

    internal var layout: shading_octaves { shading_octaves(detail: detail, roughness: roughness, lacunarity: lacunarity, damping: damping, advection: advection, turn: Float(turn.radians)) }
}

@DefaultedCodable @MemberwiseInit(.public) public struct Noise: Equatable, Sendable {
    @TaggedCodable(tag: "basis") public enum Basis: Equatable, Sendable {
        case perlin(fractal: shading_fractal = .fbm, offset: Float = 0, gain: Float = 1)
        case voronoi(feature: shading_voronoi_feature = .f1, exponent: Float = 2, randomness: Float = 1, smoothness: Float = 0, sizes: Float = 0)
        case cells(wall: Float = 0.1, spread: Float = 0, corner: Float = 0, sizes: Float = 0, randomness: Float = 1)
        case gabor(frequency: Float = 1, anisotropy: Float = 0, orientation: Angle = .zero)
        case magic(depth: UInt32 = 2)
        case wave(kind: shading_wave_type = .bands, profile: shading_wave_profile = .sine, phase: Float = 0, detailScale: Float = 1)
        case shard(sharpness: Float = 1, count: UInt32 = 1)
        case white

        fileprivate var unit: Float {
            switch self {
            case .magic: 2 * .pi / 5
            case .perlin, .voronoi, .cells, .gabor, .wave, .shard, .white: 1
            }
        }

        fileprivate var period: Double? {
            switch self {
            case .magic: 2 * .pi
            case .wave: 1
            case .perlin, .voronoi, .cells, .gabor, .shard, .white: nil
            }
        }
    }

    public var basis: Basis = .perlin()
    public var octaves: Octaves = Octaves()
    public var distortion: Float = 0
    public var stages: UInt32 = 0
    public var dimensions: Int32 = 3
    public var drift: CGSize = .zero
    public var changesPerSecond: Double = 0
    public var period: Double = 0

    internal var isMoving: Bool { drift != .zero || changesPerSecond != 0 }

    internal func layout(cell: CGSize, time: Double, seed: shading_random_seed = .init()) -> field_noise {
        let turned = period > 0 ? 0 : changesPerSecond * time
        let travel = period > 0 ? 0 : time
        let length = SIMD2(max(.leastNormalMagnitude, Float(cell.width)), max(.leastNormalMagnitude, Float(cell.height)))
        let unit = basis.unit
        var source = field_noise()
        source.wavelength = .init(x: unit * length.x, y: dimensions > 1 ? unit * length.y : 0, z: dimensions > 2 && (period <= 0 || changesPerSecond == 0) ? unit * length.x : 0)
        source.place.origin = .init(
            x: Float(Double(drift.width) * travel), y: Float(Double(drift.height) * travel),
            z: -length.x * Float(basis.period.map { period in turned.truncatingRemainder(dividingBy: period) } ?? turned))
        source.period = Float(max(period, 0))
        source.drift = period > 0 ? .init(x: Float(drift.width), y: Float(drift.height), z: 0) : .init()
        source.evolution = period > 0 ? Float(abs(changesPerSecond)) : 0
        source.seed = seed.hashed
        source.octaves = octaves.layout
        source.distortion = distortion
        source.stages = stages
        source.impulses = 8
        switch basis {
        case .perlin(let fractal, let offset, let gain):
            source.basis = .perlin
            source.perlin = shading_perlin(fractal: fractal, offset: offset, gain: gain)
        case .voronoi(let feature, let exponent, let randomness, let smoothness, let sizes):
            source.basis = .voronoi
            source.voronoi = shading_voronoi(feature: feature, exponent: exponent, randomness: randomness, smoothness: smoothness, sizes: sizes, wall: 0, wall_spread: 0, corner: 0)
        case .cells(let wall, let spread, let corner, let sizes, let randomness):
            source.basis = .voronoi
            source.voronoi = shading_voronoi(feature: .walls, exponent: 2, randomness: randomness, smoothness: 0, sizes: sizes, wall: wall, wall_spread: spread, corner: corner)
        case .gabor(let frequency, let anisotropy, let orientation):
            source.basis = .gabor
            source.gabor = shading_gabor(frequency: frequency, anisotropy: anisotropy, orientation: Float(orientation.radians))
        case .magic(let depth):
            source.basis = .magic
            source.magic = shading_magic(depth: depth)
        case .wave(let kind, let profile, let phase, let detailScale):
            source.basis = .wave
            source.wave = shading_wave_noise(type: kind, profile: profile, phase: phase, detail_scale: detailScale)
        case .shard(let sharpness, let count):
            source.basis = .shard
            source.shard = shading_shard(sharpness: sharpness, count: count)
        case .white: source.basis = .white
        }
        return source
    }
}
