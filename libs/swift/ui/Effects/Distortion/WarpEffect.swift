public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
internal import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum WarpFunction: String, EffectFunction {
    case heatHaze = "heat_haze"
    case lens = "lens_warp"
    case planar = "planar_warp"
    case panorama = "panorama_warp"
    case panoramaPeriodic = "panorama_periodic"
    case edgeCurl = "edge_curl"
    case liquify
    case mesh = "mesh_warp"
    case twirl = "twirl_warp"
    case bulge = "bulge_warp"
    case wave = "wave_warp"
    case kaleidoscope = "kaleidoscope_warp"
    case polar
    case polarInverse = "polar_inverse"
    case shake = "shake_warp"
    case ripple
    case displacement
    case emboss
    case pixelSort = "pixel_sort"

    var usage: Shader.UsageType { .layerEffect }
    var moves: Bool { self != .emboss }
}

public enum WarpEffect: Sendable {
    @MemberwiseInit(.public) public struct Octaves: Hashable, Sendable {
        public var detail: Float = 2
        public var roughness: Float = 0.5
        public var lacunarity: Float = 2

        fileprivate var layout: NoiseOctaves { NoiseOctaves(detail: min(max(0, detail), 15), roughness: min(max(0, roughness), 1), lacunarity: max(1, lacunarity)) }
    }

    @MemberwiseInit(.public) public struct Noise: Equatable, Sendable {
        public enum Basis: Equatable, Sendable {
            case perlin(fractal: FractalKind = .fbm, offset: Float = 0, gain: Float = 1)
            case voronoi(feature: VoronoiFeature = .f1, exponent: Float = 2, randomness: Float = 1, smoothness: Float = 0)
            case gabor(frequency: Float = 1, anisotropy: Float = 0, orientation: Angle = .zero)
            case magic(depth: UInt32 = 2)
            case wave(kind: WaveKind = .bands, profile: WaveProfile = .sine, phase: Float = 0, detailScale: Float = 1)
            case white
        }

        public var basis: Basis = .perlin()
        public var octaves: Octaves = Octaves()
        public var distortion: Float = 0
        public var dimensions: Int32 = 3
        public var drift: CGSize = .zero
        public var evolution: CGFloat = 0

        internal func layout(cell: CGSize, rise: CGFloat, evolution extra: CGFloat, time: Double) -> NoiseSourceParameters {
            let elapsed = Float(time)
            var source = NoiseSourceParameters()
            source.scaleX = max(.leastNormalMagnitude, Float(cell.width))
            source.scaleY = max(.leastNormalMagnitude, Float(cell.height))
            source.driftX = Float(drift.width) * elapsed
            source.driftY = Float(drift.height + rise) * elapsed
            source.evolution = Float(evolution + extra) * elapsed
            source.octaves = octaves.layout
            source.distortion = max(0, distortion)
            source.dimensions = min(max(1, dimensions), 4)
            switch basis {
            case .perlin(let fractal, let offset, let gain):
                source.basis = .perlin
                source.perlin = PerlinParameters(fractal: fractal, offset: offset, gain: gain)
            case .voronoi(let feature, let exponent, let randomness, let smoothness):
                source.basis = .voronoi
                source.voronoi = VoronoiParameters(feature: feature, exponent: max(0.01, exponent), randomness: min(max(0, randomness), 1), smoothness: min(max(0, smoothness), 1))
            case .gabor(let frequency, let anisotropy, let orientation):
                source.basis = .gabor
                source.gabor = GaborParameters(frequency: max(0.01, frequency), anisotropy: min(max(0, anisotropy), 1), orientation: Float(orientation.radians))
            case .magic(let depth):
                source.basis = .magic
                source.magic = MagicParameters(depth: depth)
            case .wave(let kind, let profile, let phase, let detailScale):
                source.basis = .wave
                source.wave = WaveNoiseParameters(type: kind, profile: profile, phase: phase, detailScale: max(0.01, detailScale))
            case .white: source.basis = .white
            }
            return source
        }
    }

    @MemberwiseInit(.public) public struct Wave: Equatable, Sendable {
        public var profile: WaveProfile = .sine
        public var count: Int32 = 3
        public var wavelength: ClosedRange<Float> = 0.12...0.25
        public var amplitude: ClosedRange<Float> = 0.5...1
        public var amount: SIMD2<Float> = SIMD2(repeating: 0.006)
        public var direction: Angle = .zero
        public var spread: Angle = .zero
        public var phase: Float = 0
        public var decay: Float = 1.8
        public var turn: Angle = .zero
        public var radius: Float = 0.75
        public var seed: Int32 = 0

        public static let counts: ClosedRange<Int32> = 1...64

        public static var ripple: Self { Self() }

        fileprivate func layout(elapsed: Double, rate: CGFloat) -> WaveParameters {
            WaveParameters(
                profile: profile, count: min(count, Self.counts.upperBound), wavelength: SIMD2(wavelength.lowerBound, wavelength.upperBound),
                amplitude: SIMD2(amplitude.lowerBound, amplitude.upperBound), amount: amount, direction: Float(direction.radians), spread: Float(spread.radians),
                shift: phase - Float(elapsed * rate), decay: max(0, decay), turn: Float(turn.radians), radius: max(0, radius),
                seed: SeedParameters(seed: seed, period: 0, stream: SeedStream.waveWarp.rawValue))
        }
    }

    public enum PanoramaProjection: Equatable, Sendable {
        case rectilinear(fieldOfView: Angle = .degrees(60))
        case equirectangular
        case cylindrical(sweep: Angle = .degrees(180), height: Float = 0)
        case equidistant(sweep: Angle = .degrees(180))
        case equisolid(sweep: Angle = .degrees(180), fullTurn: Float = 2 * 10.5 / 12)
        case mirrorBall
        case stereographic(sweep: Angle = .degrees(180))
        case panini(field: Angle = .degrees(60), distance: Float = 1, compression: Float = 0)

        fileprivate func layout(extent: SIMD2<Float>) -> ProjectionParameters? {
            let validExtent = extent.x.isFinite && extent.y.isFinite && extent.x > 0 && extent.y > 0
            let aspect = extent.y / extent.x
            let mirrorRatio = min(extent.x, extent.y) / (4 * extent.x)
            func parameters(
                kind: ProjectionKind, upright: UInt32 = 0, across: TextureWrapMode = .transparentBlack, down: TextureWrapMode = .transparentBlack, center: SIMD2<Float> = .zero,
                size: SIMD2<Float> = .zero, sweep: Float = 0, focalRatio: Float = 0, panini: SIMD2<Float> = .zero
            ) -> ProjectionParameters {
                ProjectionParameters(
                    kind: kind, upright: upright, width: UInt32(min(extent.x.rounded(.up), Float(UInt32.max).nextDown)), height: UInt32(min(extent.y.rounded(.up), Float(UInt32.max).nextDown)),
                    across: across, down: down, center: center, size: size, hasDistortion: 0, distortion: LensDistortionParameters(), sweep: sweep, focalRatio: focalRatio, panini: panini, alpha: 0)
            }
            return switch self {
            case _ where !validExtent: nil
            case .rectilinear(let fieldOfView):
                {
                    let radians = fieldOfView.radians
                    let span = Float(2 * tan(0.5 * radians))
                    return radians.isFinite && radians > 0 && radians < .pi ? parameters(kind: .rectilinear, size: SIMD2(span, span * aspect)) : nil
                }()
            case .equirectangular: parameters(kind: .equirectangular, upright: 1, across: .periodic, down: .clamp)
            case .cylindrical(let sweep, let vertical):
                {
                    let radians = Float(sweep.radians)
                    return radians.isFinite && radians > 0 && vertical.isFinite ? parameters(kind: .cylindrical, upright: 1, center: SIMD2(0, vertical), size: SIMD2(radians, radians * aspect)) : nil
                }()
            case .equidistant(let sweep):
                {
                    let radians = Float(sweep.radians)
                    return radians.isFinite && radians > 0 ? parameters(kind: .equidistant, sweep: radians) : nil
                }()
            case .equisolid(let sweep, let fullTurn):
                {
                    let radians = Float(sweep.radians)
                    let ratio = fullTurn * mirrorRatio
                    return radians.isFinite && radians > 0 && radians <= 2 * .pi && ratio.isFinite && ratio > 0 && (0.5 / ratio).isFinite
                        ? parameters(kind: .equisolid, sweep: radians, focalRatio: ratio) : nil
                }()
            case .mirrorBall: parameters(kind: .equisolid, sweep: 2 * .pi, focalRatio: mirrorRatio)
            case .stereographic(let sweep):
                {
                    let radians = Float(sweep.radians)
                    return radians.isFinite && radians > 0 && radians < 2 * .pi ? parameters(kind: .stereographic, sweep: radians) : nil
                }()
            case .panini(let field, let distance, let compression):
                {
                    let half = Float(0.5 * field.radians)
                    let cosine = cos(half)
                    let sine = sin(half)
                    let horizontal = distance + cosine > 0 && distance * cosine + 1 > 0
                    let vertical = compression == 0 || (cosine > 0 && compression * sine * sine / (1 + cosine) + cosine > 0)
                    return half.isNormal && half > 0 && half < .pi && distance.isFinite && distance >= 0 && compression.isFinite && horizontal && vertical
                        ? parameters(kind: .panini, upright: 1, sweep: Float(field.radians), panini: SIMD2(distance, compression)) : nil
                }()
            }
        }
    }
}

// --- [FIELDS]

extension WarpEffect {
    @MemberwiseInit(.public) public struct HeatVibration: DrawnEffect {
        public var amplitude: Varying = 0.004
        public var cell: CGSize = CGSize(width: 0.05, height: 0.022)
        public var vertical: CGFloat = 0.35
        public var rise: CGFloat = 0.35
        public var evolution: CGFloat = 0.35
        public var noise: Noise = Noise()
        public var seed: Int32 = 0

        public var drivers: EffectDriver { (amplitude.follows?.drivers ?? []).union(rise != 0 || evolution != 0 || noise.drift != .zero || noise.evolution != 0 ? .clock : []) }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let field = noise.layout(cell: cell, rise: rise, evolution: evolution, time: context.time)
            let record = HeatHazeRecord(
                amplitude: amplitude.record(at: context.time), source: field, seed: SeedParameters(seed: seed, period: 0, stream: SeedStream.turbulence.rawValue), vertical: Float(vertical))
            let reach = abs(record.amplitude.value) * size.extent.min() * SIMD2(1, abs(record.vertical))
            return EffectDraw(warp: .heatHaze, record, images: [amplitude.follows?.picture(in: size)?.image], reach: reach)
        }
    }

    @MemberwiseInit(.public) public struct WaveEquation: DrawnEffect {
        public var waves: Wave = .ripple
        public var rate: CGFloat = 0.8
        public var center: UnitPoint = .center

        public var drivers: EffectDriver { rate != 0 ? .clock : [] }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let wave = waves.layout(elapsed: context.time, rate: rate)
            let reach = simd_abs(wave.amount) * max(abs(wave.amplitude.x), abs(wave.amplitude.y)) * size.extent.min()
            return waves.count >= 1 && waves.wavelength.lowerBound > 0 ? EffectDraw(warp: .wave, wave, about: center, reach: reach) : .unchanged
        }
    }

    @MemberwiseInit(.public) public struct Twirl: DrawnEffect {
        public var angle: Angle = .degrees(60)
        public var radius: CGFloat = 0.5
        public var falloff: CGFloat = 1
        public var arms: Int32 = 0
        public var armOffset: Angle = .zero
        public var center: UnitPoint = .center

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = TwirlParameters(angle: Float(angle.radians), radius: Float(max(0, radius)), falloff: Float(falloff), arms: arms, armOffset: Float(armOffset.radians))
            let extent = size.extent
            return EffectDraw(warp: .twirl, record, about: center, reach: SIMD2(repeating: min(simd_length(extent), 2 * record.radius * extent.min())))
        }
    }

    @MemberwiseInit(.public) public struct Bulge: DrawnEffect {
        public var amount: CGFloat = 0.35
        public var axes: SIMD2<Float> = .one
        public var radius: CGFloat = 0.5
        public var center: UnitPoint = .center

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = BulgeParameters(amount: Float(amount), axes: axes, radius: Float(max(0, radius)))
            let extent = size.extent
            return EffectDraw(warp: .bulge, record, about: center, reach: SIMD2(repeating: min(simd_length(extent), abs(record.amount) * record.radius * extent.min())))
        }
    }

    @MemberwiseInit(.public) public struct Kaleidoscope: DrawnEffect {
        public var mirrors: Int32 = 3
        public var rotation: Angle = .degrees(90)
        public var zoom: CGFloat = 1
        public var center: UnitPoint = .center

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = KaleidoscopeParameters(count: max(1, mirrors), rotation: Float(rotation.radians), zoom: Float(max(0.01, zoom)))
            return EffectDraw(warp: .kaleidoscope, record, about: center, reach: size.extent)
        }
    }

    @MemberwiseInit(.public) public struct Polar: DrawnEffect {
        public enum Conversion: Equatable, Sendable {
            case polarToRectangular
            case rectangularToPolar
        }

        public var conversion: Conversion = .rectangularToPolar
        public var center: UnitPoint = .center
        public var feather: Angle = .degrees(12)

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            EffectDraw(warp: conversion == .rectangularToPolar ? .polarInverse : .polar, SIMD3(center.vector, Float(feather.degrees / 360)), reach: size.extent)
        }
    }

    @MemberwiseInit(.public) public struct Displacement: DrawnEffect {
        public var strength: CGFloat = 14
        public var map: Coverage? = .clouds(scale: 0.15)
        public var sampleRadius: CGFloat = 1
        public var axes: SIMD2<Float> = .one

        public var drivers: EffectDriver { map?.drivers ?? [] }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let amount = axes * Float(strength)
            let radius = Float(sampleRadius * context.pixelLength)
            let record = DisplacementRecord(map: (map ?? .whole).record(at: context.time), strength: amount, radius: radius, photographic: map == nil ? 1 : 0)
            let reach = simd_max(SIMD2(repeating: radius), simd_abs(amount))
            return radius.isNormal && radius > 0 && amount.x.isFinite && amount.y.isFinite && amount != .zero
                ? EffectDraw(warp: .displacement, record, images: [map?.picture(in: size)?.image], reach: reach) : .unchanged
        }
    }

    @MemberwiseInit(.public) public struct EdgeCurl: DrawnEffect {
        public var edgeBand: CGFloat = 0.18
        public var curl: CGFloat = 18
        public var pinch: CGFloat = 0.015

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = EdgeCurlRecord(band: Float(min(max(edgeBand, .leastNormalMagnitude), 0.5)), curl: Float(curl), pinch: Float(pinch))
            return EffectDraw(warp: .edgeCurl, record, reach: SIMD2(size.extent.x * 0.5 * abs(record.pinch), abs(record.curl)))
        }
    }

    @MemberwiseInit(.public) public struct Liquify: DrawnEffect {
        public enum Mode: CaseIterable, Sendable {
            case push
            case pinch
            case twirl
        }

        public var center: UnitPoint = .center
        public var radius: CGFloat = 64
        public var strength: CGFloat = 0.85
        public var mode: Mode = .push
        public var falloff: CGFloat = 2
        public var pressure: CGFloat = 0.03
        public var turn: Angle = .degrees(27)

        public var drivers: EffectDriver { .drag }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let velocity = context.interaction.velocity
            let gain = Float(strength)
            let translation = SIMD2(Float(velocity.dx), Float(velocity.dy)) * (Float(pressure) * gain)
            let reach = Float(max(context.pixelLength, radius))
            let record = LiquifyRecord(
                center: context.interaction.location(resting: center).vector, travel: mode == .push ? translation : .zero, radius: reach, pressure: mode == .pinch ? -gain : 0,
                turn: mode == .twirl ? -Float(turn.radians) * gain : 0, falloff: Float(max(1, falloff)))
            let expansion = min(simd_length(size.extent), abs(1 - exp2(record.pressure)) * reach + min(2, abs(record.turn)) * reach)
            return EffectDraw(warp: .liquify, record, reach: simd_abs(record.travel) + expansion)
        }
    }

    @MemberwiseInit(.public) public struct MeshDeform: DrawnEffect {
        public var offset: CGSize = .zero
        public var bulge: CGFloat = 0.15
        public var twist: Angle = .degrees(12)

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let limit = 1 - CGFloat.ulpOfOne
            let record = MeshWarpRecord(offset: offset.extent, bulge: Float(min(max(bulge, -limit), limit / 2)), twist: Float(twist.radians))
            let expansion = (abs(record.bulge) + min(2, abs(record.twist))) * size.extent.min() * 0.5
            return EffectDraw(warp: .mesh, record, reach: simd_abs(record.offset) * size.extent + expansion)
        }
    }

    @MemberwiseInit(.public) public struct CameraShake: DrawnEffect {
        public var travel: SIMD2<Float> = SIMD2(repeating: 0.003)
        public var turn: Angle = .degrees(0.15)
        public var sway: Float = 0.8
        public var tremor: Float = 5
        public var tremorMix: Float = 0.25
        public var coupling: Float = 0.5
        public var zoom: Float = 1
        public var octaves: Octaves = Octaves()
        public var seed: Int32 = 0

        public var drivers: EffectDriver { sway != 0 || tremor != 0 ? .clock : [] }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let gain = Float(turn.radians)
            let pose = PoseShakeParameters(
                rate: tremor, sway: sway, tremor: min(max(0, tremorMix), 1), coupling: min(max(0, coupling), 1), amplitude: travel, rotation: gain, zoom: max(zoom, 0.01), octaves: octaves.layout,
                seed: SeedParameters(seed: seed, period: 0, stream: SeedStream.cameraShake.rawValue))
            let expansion: Float = 0.5 * simd_length(size.extent) * (min(2, abs(gain)) + max(pose.zoom, 1 / pose.zoom) - 1)
            return EffectDraw(warp: .shake, Float(context.time), payload: Data(elements: [pose]), reach: simd_abs(travel) * size.extent.min() + expansion)
        }
    }

    @MemberwiseInit(.public) public struct Emboss: DrawnEffect {
        public var strength: CGFloat = 1.25
        public var angle: Angle = .degrees(-45)
        public var grayMix: CGFloat = 0
        public var sampleRadius: CGFloat = 1
        public var midpoint: CGFloat = 0.5

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = EmbossRecord(
                facing: angle.direction, strength: Float(strength), gray: Float(min(max(grayMix, 0), 1)), radius: Float(sampleRadius * context.pixelLength), midpoint: Float(min(max(midpoint, 0), 1)))
            return record.radius.isFinite && record.radius >= 0 && record.facing.x.isFinite && record.facing.y.isFinite && record.strength.isFinite
                ? EffectDraw(warp: .emboss, record, reach: simd_abs(record.facing) * record.radius) : .unchanged
        }
    }
}

// --- [PROJECTIONS]

extension WarpEffect {
    @MemberwiseInit(.public) public struct Panorama: DrawnEffect {
        public var output: PanoramaProjection = .rectilinear()
        public var input: PanoramaProjection = .rectilinear()
        public var heading: Angle = .degrees(5)
        public var elevation: Angle = .zero
        public var roll: Angle = .zero

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let extent = size.extent
            let about = { (angle: Angle, axis: SIMD3<Float>) in simd_quatf(angle: Float(angle.radians), axis: axis) }
            let turn = about(roll, SIMD3(0, 0, 1)) * about(elevation, SIMD3(1, 0, 0)) * about(-heading, SIMD3(0, 1, 0))
            return switch (input.layout(extent: extent), output.layout(extent: extent)) {
            case (let source?, let destination?):
                EffectDraw(
                    warp: source.kind == .equirectangular ? .panoramaPeriodic : .panorama, PanoramaRecord(output: destination, input: source, turn: turn.inverse.vector), reach: extent)
            case (nil, _), (_, nil): .unchanged
            }
        }
    }

    @MemberwiseInit(.public) public struct Affine: DrawnEffect {
        public var transform: CGAffineTransform = CGAffineTransform(a: 0.98, b: 0, c: 0, d: 0.98, tx: 0.01, ty: 0.01)

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let across = SIMD3(Float(transform.a), Float(transform.b), 0)
            let down = SIMD3(Float(transform.c), Float(transform.d), 0)
            return EffectDraw(homography: simd_float3x3(across, down, SIMD3(Float(transform.tx), Float(transform.ty), 1)), extent: size.extent)
        }
    }

    @MemberwiseInit(.public) public struct CornerPin: DrawnEffect {
        public var topLeft: UnitPoint = UnitPoint(x: 0.03, y: 0.02)
        public var topRight: UnitPoint = UnitPoint(x: 0.97, y: 0.02)
        public var bottomRight: UnitPoint = .bottomTrailing
        public var bottomLeft: UnitPoint = .bottomLeading
        public var inverse: Bool = false

        private var homography: simd_float3x3? {
            let (topLeft, topRight, bottomRight, bottomLeft) = (topLeft.vector, topRight.vector, bottomRight.vector, bottomLeft.vector)
            let edges = simd_float2x2(topRight - bottomRight, bottomLeft - bottomRight)
            let perspective = edges.inverse * (topLeft - topRight + bottomRight - bottomLeft)
            let depths = SIMD2<Float>.one + perspective
            let horizontal = topRight * depths.x - topLeft
            let vertical = bottomLeft * depths.y - topLeft
            let matrix = simd_float3x3(SIMD3(horizontal, perspective.x), SIMD3(vertical, perspective.y), SIMD3(topLeft, 1))
            let determinant = matrix.determinant
            return determinant.isFinite && determinant > 0 && depths.x > 0 && depths.y > 0 && 1 + perspective.x + perspective.y > 0 ? matrix : nil
        }

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            homography.map { matrix in EffectDraw(homography: inverse ? matrix : matrix.inverse, extent: size.extent) } ?? .unchanged
        }
    }

    @MemberwiseInit(.public) public struct Reprojection: DrawnEffect {
        public var tiltX: CGFloat = 0
        public var tiltY: CGFloat = 0.15
        public var zoom: CGFloat = 1

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let tilt = SIMD2(Float(tiltX), Float(tiltY))
            let near = Float(max(0.25, zoom))
            let gradient = tilt / max(1, (abs(tilt.x) + abs(tilt.y)) / 1.6) * near
            let origin = near - 0.5 * (gradient.x + gradient.y)
            let x = SIMD3<Float>(1 + 0.5 * gradient.x, 0.5 * gradient.x, gradient.x)
            let y = SIMD3<Float>(0.5 * gradient.y, 1 + 0.5 * gradient.y, gradient.y)
            let shift: Float = 0.5 * (origin - 1)
            return EffectDraw(homography: simd_float3x3(x, y, SIMD3(shift, shift, origin)), extent: size.extent)
        }
    }

    @MemberwiseInit(.public) public struct Lens: DrawnEffect {
        public enum Direction: Equatable, Sendable {
            case distort
            case correct
        }

        public var k1: CGFloat = -0.18
        public var k2: CGFloat = 0.04
        public var p1: CGFloat = 0
        public var p2: CGFloat = 0
        public var k3: CGFloat = 0
        public var zoom: CGFloat = 1
        public var fit: CGFloat = 1
        public var direction: Direction = .distort

        public func draw(in size: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let lens = LensDistortionParameters(k1: Float(k1), k2: Float(k2), p1: Float(p1), p2: Float(p2), k3: Float(k3))
            let window = window(of: lens, extent: size.extent)
            let record = LensWarpRecord(lens: lens, center: window.center, scale: window.scale, inverse: direction == .correct ? 1 : 0)
            return EffectDraw(warp: .lens, record, reach: size.extent)
        }

        private func window(of lens: LensDistortionParameters, extent: SIMD2<Float>) -> (center: SIMD2<Float>, scale: SIMD2<Float>) {
            let zoom = Float(max(0.01, zoom))
            let fit = Float(min(max(0, fit), 1))
            let base: (center: SIMD2<Float>, scale: SIMD2<Float>) = (.zero, SIMD2(repeating: 1 / zoom))
            func fitted() -> (center: SIMD2<Float>, scale: SIMD2<Float>) {
                let aspect = extent / simd_length(extent)
                let steps = 32
                let offsets = (0...steps).map { 2 * Float($0) / Float(steps) - 1 }
                let map = direction == .distort ? lens.undistorted : lens.distorted
                func edge(_ normal: SIMD2<Float>) -> Float? {
                    let tangent = SIMD2(normal.y, normal.x)
                    let samples = offsets.compactMap { offset in map((normal + offset * tangent) * aspect).map { simd_dot($0, normal) } }
                    return samples.count == offsets.count ? samples.min() : nil
                }
                switch (edge(SIMD2(-1, 0)), edge(SIMD2(1, 0)), edge(SIMD2(0, -1)), edge(SIMD2(0, 1))) {
                case (let left?, let right?, let top?, let bottom?) where left + right > 0 && top + bottom > 0:
                    let center = 0.5 * SIMD2(right - left, bottom - top)
                    let scale = min((left + right) / (2 * aspect.x), (top + bottom) / (2 * aspect.y))
                    let corners = [SIMD2(-aspect.x, -aspect.y), SIMD2(aspect.x, -aspect.y), SIMD2(aspect.x, aspect.y), SIMD2(-aspect.x, aspect.y)]
                    let usable = direction == .correct || corners.allSatisfy { simd_length_squared(center + $0 * scale) <= lens.fold }
                    return scale.isFinite && usable ? (center * fit, SIMD2(repeating: (1 + (scale - 1) * fit) / zoom)) : base
                default: return base
                }
            }
            return fit > 0 && extent.x.isFinite && extent.y.isFinite && extent.x > 0 && extent.y > 0 ? fitted() : base
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == WarpEffect.HeatVibration {
    public static var heatVibration: Self { Self() }
    public static var underwater: Self { Self(amplitude: 0.015, cell: CGSize(width: 0.23, height: 0.11), vertical: 0.85, rise: 0.045, evolution: 0.24) }
    public static var oldGlass: Self { Self(amplitude: 0.009, cell: CGSize(width: 0.038, height: 0.21), vertical: 0.55, rise: 0, evolution: 0) }
}
extension SurfaceEffect where Self == WarpEffect.WaveEquation { public static var waveEquation: Self { Self() } }
extension SurfaceEffect where Self == WarpEffect.Twirl { public static var twirl: Self { Self() } }
extension SurfaceEffect where Self == WarpEffect.Bulge { public static var bulge: Self { Self() } }
extension SurfaceEffect where Self == WarpEffect.Kaleidoscope { public static var kaleidoscope: Self { Self() } }
extension SurfaceEffect where Self == WarpEffect.Polar { public static var polar: Self { Self() } }
extension SurfaceEffect where Self == WarpEffect.Displacement { public static var displacement: Self { Self() } }
extension SurfaceEffect where Self == WarpEffect.EdgeCurl { public static var edgeCurl: Self { Self() } }
extension SurfaceEffect where Self == WarpEffect.Liquify { public static var liquify: Self { Self() } }
extension SurfaceEffect where Self == WarpEffect.MeshDeform { public static var meshDeform: Self { Self() } }
extension SurfaceEffect where Self == WarpEffect.CameraShake { public static var cameraShake: Self { Self() } }
extension SurfaceEffect where Self == WarpEffect.Emboss { public static var emboss: Self { Self() } }
extension SurfaceEffect where Self == WarpEffect.Panorama { public static var panorama: Self { Self() } }
extension SurfaceEffect where Self == WarpEffect.CornerPin { public static var cornerPin: Self { Self() } }
extension SurfaceEffect where Self == WarpEffect.Reprojection { public static var reprojection: Self { Self() } }
extension SurfaceEffect where Self == WarpEffect.Lens { public static var lensWarp: Self { Self() } }

extension CGSize { internal var extent: SIMD2<Float> { SIMD2(Float(width), Float(height)) } }

extension UnitPoint { fileprivate var vector: SIMD2<Float> { SIMD2(Float(x), Float(y)) } }

extension EffectDraw {
    internal init(warp function: WarpFunction, _ record: some BitwiseCopyable, payload: Data = Data(), images: [Image?] = [], reach: SIMD2<Float>) {
        self.init(function, record, payload: payload, images: images, reach: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)))
    }

    fileprivate init(warp function: WarpFunction, _ field: some BitwiseCopyable, about center: UnitPoint, reach: SIMD2<Float>) {
        self.init(warp: function, center.vector, payload: Data(elements: [field]), reach: reach)
    }

    fileprivate init(homography matrix: simd_float3x3, extent: SIMD2<Float>) {
        let (x, y, z) = matrix.columns
        let record = PackedFloat4x4(rows: (SIMD4(x.x, x.y, 0, x.z), SIMD4(y.x, y.y, 0, y.z), SIMD4(0, 0, 1, 0), SIMD4(z.x, z.y, 0, z.z)))
        let corners = [SIMD2<Float>.zero, SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)]
        let bounds = corners.reduce((nearest: Float.infinity, reach: SIMD2<Float>.zero)) { bounds, corner in
            let point = matrix * SIMD3(corner.x, corner.y, 1)
            let offset = SIMD2(point.x, point.y) - point.z * corner
            return (min(bounds.nearest, point.z), simd_max(bounds.reach, simd_abs(offset)))
        }
        let remainder = simd_abs(SIMD2(x.z, y.z)) * 0.25
        self.init(warp: .planar, record, reach: bounds.nearest > 0 ? extent * simd_min(.one, (bounds.reach + remainder) / bounds.nearest) : extent)
    }
}
