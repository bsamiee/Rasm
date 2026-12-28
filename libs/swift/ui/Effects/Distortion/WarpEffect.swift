public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum WarpFunction: String, EffectFunction {
    case warp
    case ripple
    case displacement
    case emboss
    case pixelSort = "pixel_sort"

    var usage: Shader.UsageType { .layerEffect }
    var moves: Bool { self != .emboss }
    var textureName: String? {
        switch self {
        case .warp, .pixelSort: nil
        case .ripple, .displacement, .emboss: "image_\(name)"
        }
    }
}

public protocol CoordinateWarp: DrawnEffect { func warp(in size: CGSize, pointLength: CGFloat, context: EffectContext) -> WarpDrawing? }

public struct WarpDrawing: Sendable {
    internal let maps: [ImageWarp.Map]
    internal let share: Varying
    internal let reach: SIMD2<Float>

    public init(_ maps: [ImageWarp.Map], share: Varying = 1, reach: SIMD2<Float>) { (self.maps, self.share, self.reach) = (maps, share, reach) }

    fileprivate init(_ displacement: ImageWarp.Displacement, about center: UnitPoint = .center, wrap: metal_wrap_mode_code = .mirror, share: Varying = 1, reach: SIMD2<Float>) {
        self.init([.init(.displacement(center: center.vector, displacement), across: wrap, down: wrap)], share: share, reach: reach)
    }

    fileprivate init(homography matrix: simd_float3x3, extent: SIMD2<Float>) {
        let corners = [SIMD2<Float>.zero, SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)]
        let bounds = corners.reduce((nearest: Float.infinity, reach: SIMD2<Float>.zero)) { bounds, corner in
            let point = matrix * SIMD3(corner.x, corner.y, 1)
            let offset = SIMD2(point.x, point.y) - point.z * corner
            return (min(bounds.nearest, point.z), simd_max(bounds.reach, simd_abs(offset)))
        }
        let remainder = simd_abs(SIMD2(matrix.columns.0.z, matrix.columns.1.z)) * 0.25
        let reach = bounds.nearest > 0 ? extent * simd_min(.one, (bounds.reach + remainder) / bounds.nearest) : extent
        self.init([Self.planar(matrix, extent: extent)], reach: reach)
    }

    internal init(offset: SIMD2<Float>, extent: SIMD2<Float>) {
        self.init([Self.planar(simd_float3x3(SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(offset, 1)), extent: extent)], reach: simd_abs(offset) * extent)
    }

    fileprivate static func planar(_ matrix: simd_float3x3, extent: SIMD2<Float>) -> ImageWarp.Map {
        let layer = simd_float3x3(diagonal: SIMD3(extent, 1)) * matrix * simd_float3x3(diagonal: SIMD3(1 / extent, 1))
        let (x, y, z) = layer.columns
        return .init(.planar(metal_packed_float4x4(rows: (SIMD4(x.x, x.y, 0, x.z), SIMD4(y.x, y.y, 0, y.z), SIMD4(0, 0, 1, 0), SIMD4(z.x, z.y, 0, z.z)))), across: .mirror, down: .mirror)
    }
}

public enum WarpEffect: Sendable {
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
            case voronoi(feature: metal_voronoi_feature_code = .f1, exponent: Float = 2, randomness: Float = 1, smoothness: Float = 0)
            case gabor(frequency: Float = 1, anisotropy: Float = 0, orientation: Angle = .zero)
            case magic(depth: UInt32 = 2)
            case wave(kind: metal_wave_type_code = .bands, profile: metal_wave_profile_code = .sine, phase: Float = 0, detailScale: Float = 1)
            case shard(sharpness: Float = 1, count: UInt32 = 1)
            case white

            fileprivate var period: Double? {
                switch self {
                case .magic: 2 * .pi
                case .wave: 1
                case .perlin, .voronoi, .gabor, .shard, .white: nil
                }
            }
        }

        public var basis: Basis = .perlin()
        public var octaves: Octaves = Octaves()
        public var distortion: Float = 0
        public var stages: UInt32 = 0
        public var dimensions: Int32 = 3
        public var drift: CGSize = .zero
        public var evolution: CGFloat = 0

        internal func layout(cell: CGSize, rise: CGFloat, evolution extra: CGFloat, time: Double) -> metal_noise_source_parameters {
            let turned = Double(evolution + extra) * time
            var source = metal_noise_source_parameters()
            source.scale_x = max(.leastNormalMagnitude, Float(cell.width))
            source.scale_y = max(.leastNormalMagnitude, Float(cell.height))
            source.drift_x = Float(Double(drift.width) * time)
            source.drift_y = Float(Double(drift.height + rise) * time)
            source.evolution = Float(basis.period.map { period in turned.truncatingRemainder(dividingBy: period) } ?? turned)
            source.octaves = octaves.layout
            source.distortion = max(0, distortion)
            source.stages = min(stages, metal_noise_limit_stages.rawValue)
            source.dimensions = min(max(1, dimensions), 4)
            switch basis {
            case .perlin(let fractal, let offset, let gain):
                source.basis = .perlin
                source.perlin = metal_perlin_parameters(fractal: fractal, offset: offset, gain: gain)
            case .voronoi(let feature, let exponent, let randomness, let smoothness):
                source.basis = .voronoi
                source.voronoi = metal_voronoi_parameters(feature: feature, exponent: max(0.01, exponent), randomness: min(max(0, randomness), 1), smoothness: min(max(0, smoothness), 1))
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

    @MemberwiseInit(.public) public struct Wave: Equatable, Sendable {
        public var profile: metal_wave_profile_code = .sine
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

        public static let counts: ClosedRange<Int32> = 1...Int32(wave_count_limit)

        public static var ripple: Self { Self() }

        fileprivate func layout(elapsed: Double, rate: CGFloat) -> Wave_parameters {
            Wave_parameters(
                profile: profile, count: min(count, Self.counts.upperBound), wavelength: SIMD2(wavelength.lowerBound, wavelength.upperBound),
                amplitude: SIMD2(amplitude.lowerBound, amplitude.upperBound), amount: amount, direction: Float(direction.radians), spread: Float(spread.radians), shift: phase - Float(elapsed * rate),
                decay: max(0, decay), turn: Float(turn.radians), radius: max(0, radius), seed: metal_seed_parameters(seed: seed, period: 0, stream: Wave_parameters.self))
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

        fileprivate func layout(extent: SIMD2<Float>) -> metal_projection_parameters? {
            let validExtent = extent.x.isFinite && extent.y.isFinite && extent.x > 0 && extent.y > 0
            let aspect = extent.y / extent.x
            let mirrorRatio = min(extent.x, extent.y) / (4 * extent.x)
            func parameters(
                kind: metal_projection_code, upright: UInt32 = 0, across: metal_wrap_mode_code = .transparentBlack, down: metal_wrap_mode_code = .transparentBlack, center: SIMD2<Float> = .zero,
                size: SIMD2<Float> = .zero, sweep: Float = 0, focalRatio: Float = 0, panini: SIMD2<Float> = .zero
            ) -> metal_projection_parameters {
                metal_projection_parameters(
                    kind: kind, upright: upright, width: UInt32(min(extent.x.rounded(.up), Float(UInt32.max).nextDown)), height: UInt32(min(extent.y.rounded(.up), Float(UInt32.max).nextDown)),
                    across: across, down: down, center: center, size: size, has_distortion: 0, distortion: metal_lens_distortion_parameters(), sweep: sweep, focal_ratio: focalRatio, panini: panini,
                    alpha: 0)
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
    @MemberwiseInit(.public) public struct HeatVibration: CoordinateWarp {
        public var amplitude: Varying = 0.004
        public var cell: CGSize = CGSize(width: 0.05, height: 0.022)
        public var vertical: CGFloat = 0.35
        public var rise: CGFloat = 0.35
        public var evolution: CGFloat = 0.35
        public var noise: Noise = Noise()
        public var seed: Int32 = 0

        public var drivers: EffectDriver { (amplitude.follows?.drivers ?? []).union(rise != 0 || evolution != 0 || noise.drift != .zero || noise.evolution != 0 ? .clock : []) }

        public func warp(in size: CGSize, pointLength _: CGFloat, context: EffectContext) -> WarpDrawing? {
            let turbulence = Turbulence_parameters(
                source: noise.layout(cell: cell, rise: rise, evolution: evolution, time: context.time), amount: SIMD2(1, Float(vertical)),
                seed: metal_seed_parameters(seed: seed, period: 0, stream: Turbulence_parameters.self))
            let reach = Float(abs(amplitude.value)) * size.extent.min() * SIMD2(1, abs(Float(vertical)))
            return WarpDrawing(.turbulence(turbulence), wrap: .clamp, share: amplitude, reach: reach)
        }
    }

    @MemberwiseInit(.public) public struct WaveEquation: CoordinateWarp {
        public var waves: Wave = .ripple
        public var rate: CGFloat = 0.8
        public var center: UnitPoint = .center

        public var drivers: EffectDriver { rate != 0 ? .clock : [] }

        internal func layout(at time: Double) -> Wave_parameters { waves.layout(elapsed: time, rate: rate) }

        public func warp(in size: CGSize, pointLength _: CGFloat, context: EffectContext) -> WarpDrawing? {
            let wave = layout(at: context.time)
            let reach = simd_abs(wave.amount) * max(abs(wave.amplitude.x), abs(wave.amplitude.y)) * size.extent.min()
            return waves.count >= 1 && waves.wavelength.lowerBound > 0 ? WarpDrawing(.wave(wave), about: center, reach: reach) : nil
        }
    }

    @MemberwiseInit(.public) public struct Twirl: CoordinateWarp {
        public var angle: Angle = .degrees(60)
        public var radius: CGFloat = 0.5
        public var falloff: CGFloat = 1
        public var arms: Int32 = 0
        public var armOffset: Angle = .zero
        public var center: UnitPoint = .center

        public func warp(in size: CGSize, pointLength _: CGFloat, context _: EffectContext) -> WarpDrawing? {
            let record = Twirl_parameters(angle: Float(angle.radians), radius: Float(max(0, radius)), falloff: Float(falloff), arms: arms, arm_offset: Float(armOffset.radians))
            let extent = size.extent
            return WarpDrawing(.twirl(record), about: center, reach: SIMD2(repeating: min(simd_length(extent), 2 * record.radius * extent.min())))
        }
    }

    @MemberwiseInit(.public) public struct Bulge: CoordinateWarp {
        public var amount: CGFloat = 0.35
        public var axes: SIMD2<Float> = .one
        public var radius: CGFloat = 0.5
        public var center: UnitPoint = .center

        public func warp(in size: CGSize, pointLength _: CGFloat, context _: EffectContext) -> WarpDrawing? {
            let record = Bulge_parameters(amount: Float(amount), axes: axes, radius: Float(max(0, radius)))
            let extent = size.extent
            return WarpDrawing(.bulge(record), about: center, reach: SIMD2(repeating: min(simd_length(extent), abs(record.amount) * record.radius * extent.min())))
        }
    }

    @MemberwiseInit(.public) public struct Kaleidoscope: CoordinateWarp {
        public var mirrors: Int32 = 3
        public var rotation: Angle = .degrees(90)
        public var zoom: CGFloat = 1
        public var center: UnitPoint = .center

        public func warp(in size: CGSize, pointLength _: CGFloat, context _: EffectContext) -> WarpDrawing? {
            let record = Kaleidoscope_parameters(count: max(1, mirrors), rotation: Float(rotation.radians), zoom: Float(max(0.01, zoom)))
            return WarpDrawing(.kaleidoscope(record), about: center, reach: size.extent)
        }
    }

    @MemberwiseInit(.public) public struct Polar: CoordinateWarp {
        public enum Conversion: Equatable, Sendable {
            case polarToRectangular
            case rectangularToPolar
        }

        public var conversion: Conversion = .rectangularToPolar
        public var center: UnitPoint = .center
        public var feather: Angle = .degrees(12)

        public func warp(in size: CGSize, pointLength _: CGFloat, context _: EffectContext) -> WarpDrawing? {
            let map: ImageWarp.Map =
                switch conversion {
                case .polarToRectangular: .init(.polar(center: center.vector, inverse: false), across: .mirror, down: .mirror)
                case .rectangularToPolar: .init(.polar(center: center.vector, inverse: true, feather: Float(feather.degrees / 360)), across: .periodic, down: .mirror)
                }
            return WarpDrawing([map], reach: size.extent)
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
            let record = shader_displacement(map: (map ?? .whole).record(at: context.time), strength: amount, radius: radius, photographic: map == nil ? 1 : 0)
            let reach = simd_max(SIMD2(repeating: radius), simd_abs(amount)) + Float(context.pixelLength * 0.5)
            return radius.isNormal && radius > 0 && amount.x.isFinite && amount.y.isFinite && amount != .zero
                ? EffectDraw(warp: .displacement, record, images: [map?.picture(in: size)?.image], reach: reach) : .unchanged
        }
    }

    @MemberwiseInit(.public) public struct EdgeCurl: CoordinateWarp {
        public var edgeBand: CGFloat = 0.18
        public var curl: CGFloat = 18
        public var pinch: CGFloat = 0.015

        public func warp(in size: CGSize, pointLength: CGFloat, context _: EffectContext) -> WarpDrawing? {
            let (extent, bend) = (size.extent, Float(curl * pointLength))
            let side = extent.min()
            let record = ImagingLayout.Edge_curl(half_height: 0.5 * extent.y / side, band: Float(min(max(edgeBand, .leastNormalMagnitude), 0.5)), curl: bend / side, pinch: Float(pinch))
            return WarpDrawing(.edgeCurl(record), reach: SIMD2(extent.x * 0.5 * abs(record.pinch), abs(bend)))
        }
    }

    @MemberwiseInit(.public) public struct Liquify: CoordinateWarp {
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

        public func warp(in size: CGSize, pointLength: CGFloat, context: EffectContext) -> WarpDrawing? {
            let velocity = context.interaction.velocity
            let gain = Float(strength)
            let side = size.extent.min()
            let travel = mode == .push ? SIMD2(Float(velocity.dx), Float(velocity.dy)) * (Float(pressure * pointLength) * gain) : .zero
            let reach = Float(max(context.pixelLength, radius) * pointLength)
            let stroke = Brush_stroke(
                center: .zero, travel: travel / side, radius: reach / side, pressure: mode == .pinch ? -gain : 0, turn: mode == .twirl ? -Float(turn.radians) * gain : 0,
                falloff: Float(max(1, falloff)))
            let expansion = min(simd_length(size.extent), abs(1 - exp2(stroke.pressure)) * reach + min(2, abs(stroke.turn)) * reach)
            return WarpDrawing(.brush(stroke), about: context.interaction.location(resting: center), reach: simd_abs(travel) + expansion)
        }
    }

    @MemberwiseInit(.public) public struct MeshDeform: CoordinateWarp {
        public var offset: CGSize = .zero
        public var bulge: CGFloat = 0.15
        public var twist: Angle = .degrees(12)

        public func warp(in size: CGSize, pointLength _: CGFloat, context _: EffectContext) -> WarpDrawing? {
            let limit = 1 - CGFloat.ulpOfOne
            let (swell, turn, shift) = (Float(min(max(bulge, -limit), limit / 2)), Float(twist.radians), offset.extent)
            let stroke = Brush_stroke(center: .zero, travel: .zero, radius: 0.5, pressure: log2(1 + swell), turn: -turn, falloff: 1)
            let moved = WarpDrawing.planar(simd_float3x3(SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(shift, 1)), extent: size.extent)
            let expansion = (abs(swell) + min(2, abs(turn))) * size.extent.min() * 0.5
            return WarpDrawing([.init(.displacement(center: SIMD2(repeating: 0.5), .brush(stroke)), across: .mirror, down: .mirror), moved], reach: simd_abs(shift) * size.extent + expansion)
        }
    }

    @MemberwiseInit(.public) public struct CameraShake: CoordinateWarp {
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

        public func warp(in size: CGSize, pointLength _: CGFloat, context: EffectContext) -> WarpDrawing? {
            let gain = Float(turn.radians)
            let pose = Pose_shake_parameters(
                rate: tremor, sway: sway, tremor: min(max(0, tremorMix), 1), coupling: min(max(0, coupling), 1), amplitude: travel, rotation: gain, zoom: max(zoom, 0.01), octaves: octaves.layout,
                seed: metal_seed_parameters(seed: seed, period: 0, stream: Pose_shake_parameters.self))
            let still = metal_packed_float3x2(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero))
            let expansion: Float = 0.5 * simd_length(size.extent) * (min(2, abs(gain)) + max(pose.zoom, 1 / pose.zoom) - 1)
            return WarpDrawing(
                [.init(.shake(time: Float(context.time), pose: pose, motion: still, placement: still), across: .mirror, down: .mirror)], reach: simd_abs(travel) * size.extent.min() + expansion)
        }
    }

    @MemberwiseInit(.public) public struct Emboss: DrawnEffect {
        public var strength: CGFloat = 1.25
        public var angle: Angle = .degrees(-45)
        public var grayMix: CGFloat = 0
        public var sampleRadius: CGFloat = 1
        public var midpoint: CGFloat = 0.5

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = EffectsLayout.shader_emboss(
                facing: angle.direction, strength: Float(strength), gray: Float(min(max(grayMix, 0), 1)), radius: Float(sampleRadius * context.pixelLength), midpoint: Float(min(max(midpoint, 0), 1)))
            return record.radius.isFinite && record.radius >= 0 && record.facing.x.isFinite && record.facing.y.isFinite && record.strength.isFinite
                ? EffectDraw(warp: .emboss, record, reach: simd_abs(record.facing) * record.radius) : .unchanged
        }
    }
}

// --- [PROJECTIONS]

extension WarpEffect {
    @MemberwiseInit(.public) public struct Panorama: CoordinateWarp {
        public var output: PanoramaProjection = .rectilinear()
        public var input: PanoramaProjection = .rectilinear()
        public var heading: Angle = .degrees(5)
        public var elevation: Angle = .zero
        public var roll: Angle = .zero

        public func warp(in size: CGSize, pointLength _: CGFloat, context _: EffectContext) -> WarpDrawing? {
            let extent = size.extent
            let about = { (angle: Angle, axis: SIMD3<Float>) in simd_quatf(angle: Float(angle.radians), axis: axis) }
            let turn = about(roll, SIMD3(0, 0, 1)) * about(elevation, SIMD3(1, 0, 0)) * about(-heading, SIMD3(0, 1, 0))
            return switch (input.layout(extent: extent), output.layout(extent: extent)) {
            case (let source?, let destination?):
                WarpDrawing(
                    [
                        .init(
                            .reprojection(output: destination, input: source, rotation: turn.inverse.vector), across: source.kind == .equirectangular ? .periodic : .mirror,
                            down: source.kind == .equirectangular ? .clamp : .mirror)
                    ], reach: extent)
            case (nil, _), (_, nil): nil
            }
        }
    }

    @MemberwiseInit(.public) public struct Affine: CoordinateWarp {
        public var transform: CGAffineTransform = CGAffineTransform(a: 0.98, b: 0, c: 0, d: 0.98, tx: 0.01, ty: 0.01)

        public func warp(in size: CGSize, pointLength _: CGFloat, context _: EffectContext) -> WarpDrawing? {
            let across = SIMD3(Float(transform.a), Float(transform.b), 0)
            let down = SIMD3(Float(transform.c), Float(transform.d), 0)
            return WarpDrawing(homography: simd_float3x3(across, down, SIMD3(Float(transform.tx), Float(transform.ty), 1)), extent: size.extent)
        }
    }

    @MemberwiseInit(.public) public struct CornerPin: CoordinateWarp {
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

        public func warp(in size: CGSize, pointLength _: CGFloat, context _: EffectContext) -> WarpDrawing? {
            homography.map { matrix in WarpDrawing(homography: inverse ? matrix : matrix.inverse, extent: size.extent) }
        }
    }

    @MemberwiseInit(.public) public struct Reprojection: CoordinateWarp {
        public var tiltX: CGFloat = 0
        public var tiltY: CGFloat = 0.15
        public var zoom: CGFloat = 1

        public func warp(in size: CGSize, pointLength _: CGFloat, context _: EffectContext) -> WarpDrawing? {
            let tilt = SIMD2(Float(tiltX), Float(tiltY))
            let near = Float(max(0.25, zoom))
            let gradient = tilt / max(1, (abs(tilt.x) + abs(tilt.y)) / 1.6) * near
            let origin = near - 0.5 * (gradient.x + gradient.y)
            let x = SIMD3<Float>(1 + 0.5 * gradient.x, 0.5 * gradient.x, gradient.x)
            let y = SIMD3<Float>(0.5 * gradient.y, 1 + 0.5 * gradient.y, gradient.y)
            let shift: Float = 0.5 * (origin - 1)
            return WarpDrawing(homography: simd_float3x3(x, y, SIMD3(shift, shift, origin)), extent: size.extent)
        }
    }

    @MemberwiseInit(.public) public struct Lens: CoordinateWarp {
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

        public func warp(in size: CGSize, pointLength _: CGFloat, context _: EffectContext) -> WarpDrawing? {
            let extent = size.extent
            let lens = metal_lens_distortion_parameters(k1: Float(k1), k2: Float(k2), p1: Float(p1), p2: Float(p2), k3: Float(k3))
            let window = window(of: lens, extent: extent)
            let radius = simd_length(extent) / 2
            func projection(center: SIMD2<Float>, scale: SIMD2<Float>, isBent: Bool) -> metal_projection_parameters {
                metal_projection_parameters(
                    kind: .rectilinear, upright: 0, width: UInt32(max(1, extent.x.rounded(.up))), height: UInt32(max(1, extent.y.rounded(.up))), across: .mirror, down: .mirror,
                    center: SIMD2(center.x, -center.y), size: extent / radius * scale, has_distortion: isBent ? 1 : 0, distortion: isBent ? lens : .init(), sweep: 0, focal_ratio: 0, panini: .zero,
                    alpha: 0)
            }
            let shown = projection(center: window.center, scale: window.scale, isBent: direction == .correct)
            let held = projection(center: .zero, scale: .one, isBent: direction == .distort)
            return WarpDrawing([.init(.reprojection(output: shown, input: held, rotation: SIMD4(0, 0, 0, 1)), across: .mirror, down: .mirror)], reach: extent)
        }

        private func window(of lens: metal_lens_distortion_parameters, extent: SIMD2<Float>) -> (center: SIMD2<Float>, scale: SIMD2<Float>) {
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
    internal init(warp function: WarpFunction, _ record: some BitwiseCopyable, payload: Data = Data(), images: [Image?] = [], reach: SIMD2<Float>, inlineFailure: InlinePass.Requirement? = nil) {
        self.init(function, record, payload: payload, images: images, reach: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)), inlineFailure: inlineFailure)
    }
}

extension CoordinateWarp {
    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        warp(in: size, pointLength: 1, context: context).flatMap { warp in
            let footprint = warp.maps.last?.sampling == .nearest ? 0 : Float(context.pixelLength * 0.5)
            return switch Result(catching: { () throws(RenderingError) in try ImageWarp.chain(warp.maps) }) {
            case .success(let maps):
                EffectDraw(warp: .warp, warp.share.record(at: context.time), payload: Data(maps), images: [warp.share.follows?.picture(in: size)?.image], reach: warp.reach + footprint)
            case .failure: EffectDraw(warp: .warp, UInt32.zero, reach: .zero, inlineFailure: .textureInputs)
            }
        } ?? .unchanged
    }

    public func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(source: source, image: image, destination: destination, limit: nil, coverage: nil, context: context, budget: budget, session: session, into: &graph) }

    public func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, limitedBy limit: EffectLimit, coverage: Coverage.Raster?, context: EffectContext, budget: EffectBudget,
        session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(source: source, image: image, destination: destination, limit: limit, coverage: coverage, context: context, budget: budget, session: session, into: &graph) }

    private func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, limit: EffectLimit?, coverage: Coverage.Raster?, context: EffectContext, budget: EffectBudget,
        session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let pixels = CGSize(width: source.width, height: source.height)
        try destination.requireExtent(of: [source])
        let stored = context.destination.stored(in: source.pixelFormat)
        let output = context.destination.stored(in: destination.pixelFormat)
        switch isEnabled(context: context, budget: budget) ? warp(in: pixels, pointLength: 1 / context.pixelLength, context: context) : nil {
        case nil: try graph.transferEffect(source, into: destination, context: context)
        case let warp?:
            let mask = try limit.map { limit throws(RenderingError) in try limit.prepare(coverage, over: destination, context: context, session: session, into: &graph) }
            let varying = warp.share.record(at: context.time)
            let frame = shader_effect_frame(context, in: source.pixelFormat, size: 0)
            let applies = varying.least != 1 && varying.coverage.kind != .constant
            try RenderingError.require(!applies || warp.share.follows?.readsPicture != true || image != nil, .requiredInput)
            let field: (any MTLTexture)? =
                switch (applies, mask) {
                case (false, nil): nil
                default: try graph.effectTexture(like: destination, format: .rg32Float, label: "Warp.Strength")
                }
            switch field {
            case let field?:
                let white = EffectLimit(least: 1).record(at: context.time)
                let shape = applies ? varying.coverage : Coverage.whole.record(at: context.time)
                let fraction = shader_varying(coverage: shape, value: 1, least: varying.least)
                let prepared = EffectLibrary.pass(
                    "warp_strength", textures: [field, source, applies ? image : nil, mask?.texture], buffers: [.value(frame), .value(fraction), .value(mask?.record ?? white)])
                try EffectLibrary.encode([prepared], into: &graph)
            case nil: ()
            }
            let warped = ImageWarp(warp.maps, share: varying.value, leastShare: field == nil ? 0 : -1, shareCoverage: field)
            switch (mask, field) {
            case (let mask?, let field?):
                let format: MTLPixelFormat = destination.pixelFormat == .rgba32Float && destination.device.supports32BitFloatFiltering ? .rgba32Float : .rgba16Float
                let picture = try graph.effectTexture(like: destination, format: format, label: "Warp.Picture")
                try EffectLibrary.filter(Self.self, source: source, destination: picture, context: context, session: session, into: &graph, destinationSpace: stored.linear) {
                    input, output, _ throws(RenderingError) in try warped.passes(from: input, into: output)
                }
                let target = try StorageIdentity.overlaps(source, destination) ? graph.effectTexture(like: destination, label: "Warp.Destination") : destination
                let present = EffectLibrary.pass(
                    "moved_image", textures: [target, source, picture, field],
                    buffers: [.value(frame), .value(stored.linear.displayEncoding), .value(output.displayEncoding), .value(mask.record.blending)])
                try EffectLibrary.encode([present], into: &graph)
                try graph.encode(target === destination ? [] : ImagePresentation.copy(target, into: destination))
            default:
                try EffectLibrary.filter(Self.self, source: source, destination: destination, context: context, session: session, into: &graph) { input, output, _ throws(RenderingError) in
                    try warped.passes(from: input, into: output)
                }
            }
        }
    }
}
