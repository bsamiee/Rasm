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

    var layout: shading_octaves { shading_octaves(detail: detail, roughness: roughness, lacunarity: lacunarity, damping: damping, advection: advection, turn: Float(turn.radians)) }

    func perlin(_ wavelength: SIMD2<Float>, at place: field_placement, seed: shading_random_seed) -> field_noise {
        var noise = field_noise()
        (noise.place, noise.basis, noise.seed, noise.octaves) = (place, .perlin, seed.hashed, layout)
        noise.wavelength = .init(x: wavelength.x, y: wavelength.y, z: 0)
        return noise
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct Noise: Equatable, Sendable {
    @TaggedCodable(tag: "basis") public enum Basis: Equatable, Sendable {
        case perlin(fractal: shading_fractal = .fbm, offset: Float = 0, gain: Float = 1)
        case voronoi(feature: shading_voronoi_feature = .f1, exponent: Float = 2, randomness: Float = 1, smoothness: Float = 0, sizes: Float = 0)
        case cells(wall: Float = 0.1, spread: Float = 0, corner: Float = 0, sizes: Float = 0, randomness: Float = 1)
        case gabor(frequency: Float = 1, anisotropy: Float = 0, orientation: Angle = .zero, impulses: UInt32 = shading_gabor.maximum_impulses)
        case magic(depth: UInt32 = 2)
        case wave(kind: shading_wave_type = .bands, profile: shading_wave_profile = .sine, phase: Float = 0, detailScale: Float = 1)
        case shard(sharpness: Float = 1, count: UInt32 = 1)
        case white

        fileprivate var cycle: (unit: Float, turns: Double?) {
            switch self {
            case .magic: (2 * .pi / 5, 2 * .pi)
            case .wave: (1, 1)
            case .perlin, .voronoi, .cells, .gabor, .shard, .white: (1, nil)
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

    var isMoving: Bool { drift != .zero || changesPerSecond != 0 }

    func layout(cell: CGSize, time: Double, seed: shading_random_seed = .init()) -> field_noise {
        let length = SIMD2(max(.leastNormalMagnitude, Float(cell.width)), max(.leastNormalMagnitude, Float(cell.height)))
        let (unit, turns) = basis.cycle
        var source = field_noise()
        switch period {
        case let period where period > 0:
            source.period = Float(period)
            source.drift = .init(x: Float(drift.width), y: Float(drift.height), z: 0)
            source.evolution = Float(abs(changesPerSecond))
        default:
            let turned = changesPerSecond * time
            let phase = turns.map { cycle in turned.truncatingRemainder(dividingBy: cycle) } ?? turned
            source.place.origin = .init(x: Float(Double(drift.width) * time), y: Float(Double(drift.height) * time), z: -length.x * Float(phase))
        }
        source.wavelength = .init(x: unit * length.x, y: dimensions > 1 ? unit * length.y : 0, z: dimensions > 2 && source.evolution == 0 ? unit * length.x : 0)
        (source.seed, source.octaves, source.distortion, source.stages) = (seed.hashed, octaves.layout, distortion, stages)
        source.impulses = shading_gabor.maximum_impulses
        switch basis {
        case .perlin(let fractal, let offset, let gain): (source.basis, source.perlin) = (.perlin, .init(fractal: fractal, offset: offset, gain: gain))
        case .voronoi(let feature, let exponent, let randomness, let smoothness, let sizes):
            source.basis = .voronoi
            source.voronoi = shading_voronoi(feature: feature, exponent: exponent, randomness: randomness, smoothness: smoothness, sizes: sizes, wall: 0, wall_spread: 0, corner: 0)
        case .cells(let wall, let spread, let corner, let sizes, let randomness):
            source.basis = .voronoi
            source.voronoi = shading_voronoi(feature: .walls, exponent: 2, randomness: randomness, smoothness: 0, sizes: sizes, wall: wall, wall_spread: spread, corner: corner)
        case .gabor(let frequency, let anisotropy, let orientation, let impulses):
            (source.basis, source.gabor, source.impulses) = (.gabor, .init(frequency: frequency, anisotropy: anisotropy, orientation: Float(orientation.radians)), impulses)
        case .magic(let depth): (source.basis, source.magic) = (.magic, .init(depth: depth))
        case .wave(let kind, let profile, let phase, let detailScale): (source.basis, source.wave) = (.wave, .init(type: kind, profile: profile, phase: phase, detail_scale: detailScale))
        case .shard(let sharpness, let count): (source.basis, source.shard) = (.shard, .init(sharpness: sharpness, count: count))
        case .white: source.basis = .white
        }
        return source
    }
}
