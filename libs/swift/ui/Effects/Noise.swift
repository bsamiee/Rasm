public import CoreGraphics
internal import MemberwiseInit
internal import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Octaves: Hashable, Sendable {
    public var detail: Float = 2
    public var roughness: Float = 0.5
    public var lacunarity: Float = 2
    public var damping: Float = 0
    public var advection: Float = 0
    public var turn: Angle = .zero

    internal var layout: metal_octaves_parameters {
        metal_octaves_parameters(
            detail: min(max(0, detail), Float(metal_octaves_limit_count.rawValue - 1)), roughness: min(max(0, roughness), 1), lacunarity: max(1, lacunarity), damping: min(max(0, damping), 100),
            advection: min(max(-10, advection), 10), turn: Float(turn.radians))
    }
}

@MemberwiseInit(.public) public struct Noise: Equatable, Sendable {
    public enum Basis: Equatable, Sendable {
        case perlin(fractal: metal_fractal_code = .fbm, offset: Float = 0, gain: Float = 1)
        case voronoi(feature: metal_voronoi_feature_code = .f1, exponent: Float = 2, randomness: Float = 1, smoothness: Float = 0, sizes: Float = 0)
        case cells(wall: Float = 0.1, spread: Float = 0, corner: Float = 0, sizes: Float = 0, randomness: Float = 1)
        case gabor(frequency: Float = 1, anisotropy: Float = 0, orientation: Angle = .zero)
        case magic(depth: UInt32 = 2)
        case wave(kind: metal_wave_type_code = .bands, profile: metal_wave_profile_code = .sine, phase: Float = 0, detailScale: Float = 1)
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

    internal var isMoving: Bool { drift != .zero || changesPerSecond != 0 }

    internal func layout(cell: CGSize, time: Double, seed: metal_seed_parameters = .init()) -> field_noise {
        let turned = changesPerSecond * time
        let length = SIMD2(max(.leastNormalMagnitude, Float(cell.width)), max(.leastNormalMagnitude, Float(cell.height)))
        let unit = basis.unit
        var source = field_noise()
        source.wavelength = .init(x: unit * length.x, y: dimensions > 1 ? unit * length.y : 0, z: dimensions > 2 ? unit * length.x : 0)
        source.place.origin = .init(
            x: Float(Double(drift.width) * time), y: Float(Double(drift.height) * time),
            z: -length.x * Float(basis.period.map { period in turned.truncatingRemainder(dividingBy: period) } ?? turned))
        source.seed = seed.hashed
        source.octaves = octaves.layout
        source.distortion = max(0, distortion)
        source.stages = min(stages, metal_noise_limit_stages.rawValue)
        source.impulses = 8
        switch basis {
        case .perlin(let fractal, let offset, let gain):
            source.basis = .perlin
            source.perlin = metal_perlin_parameters(fractal: fractal, offset: offset, gain: gain)
        case .voronoi(let feature, let exponent, let randomness, let smoothness, let sizes):
            source.basis = .voronoi
            source.voronoi = metal_voronoi_parameters(feature: feature, exponent: max(0.01, exponent), randomness: min(max(0, randomness), 1), smoothness: min(max(0, smoothness), 1),
                sizes: min(max(0, sizes), 1), wall: 0, wall_spread: 0, corner: 0)
        case .cells(let wall, let spread, let corner, let sizes, let randomness):
            source.basis = .voronoi
            source.voronoi = metal_voronoi_parameters(
                feature: .walls, exponent: 2, randomness: min(max(0, randomness), 1), smoothness: 0, sizes: min(max(0, sizes), 1), wall: min(max(0, wall), 1), wall_spread: min(max(0, spread), 2),
                corner: min(max(0, corner), 0.6))
        case .gabor(let frequency, let anisotropy, let orientation):
            source.basis = .gabor
            source.gabor = metal_gabor_parameters(frequency: max(0.01, frequency), anisotropy: min(max(0, anisotropy), 1), orientation: Float(orientation.radians))
        case .magic(let depth):
            source.basis = .magic
            source.magic = metal_magic_parameters(depth: depth)
        case .wave(let kind, let profile, let phase, let detailScale):
            source.basis = .wave
            source.wave = metal_wave_noise_parameters(type: kind, profile: profile, phase: phase, detail_scale: max(0.01, detailScale))
        case .shard(let sharpness, let count):
            source.basis = .shard
            source.shard = metal_shard_parameters(sharpness: max(0.02, sharpness), count: min(max(1, count), metal_noise_limit_shards.rawValue))
        case .white: source.basis = .white
        }
        return source
    }
}
