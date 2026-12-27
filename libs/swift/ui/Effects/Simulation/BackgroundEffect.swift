internal import Color
public import EffectsLayout
internal import Foundation
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum BackdropFunction: String, EffectFunction {
    case colorField = "color_field"
    case girih
    case studio
    case aurora
    case silk
    case lightThreads = "light_threads"
    case hexPulse = "hex_pulse"
    case truchet
    case layeredRidges = "layered_ridges"

    var usage: Shader.UsageType { .colorEffect }
}

public protocol BackgroundEffect: DrawnEffect {}

// --- [EFFECTS]

@MemberwiseInit(.public) public struct PointGradient: BackgroundEffect {
    @MemberwiseInit(.public) public struct Point: Equatable, Sendable {
        public var position: SIMD2<Float>
        public var color: Color
        public var drift: SIMD2<Float> = .zero
    }

    public var points: [Point] = [Point(position: SIMD2(0.18, 0.2), color: .clear), Point(position: SIMD2(0.84, 0.74), color: .teal.opacity(0.48))]
    public var falloff: Float = 3.2
    public var speed: Float = 0
    public var grain: Float = 1
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { speed != 0 && points.contains { point in point.drift != .zero } ? .clock : [] }
    public var authoredColors: Set<Color> { Set(points.map(\.color)) }

    private func field(in context: EffectContext) -> (record: EffectsLayout.shader_color_field, points: [shader_color_point], colors: [SIMD4<Float>]) {
        let drawn = points.prefix(Int(shader_most_color_points))
        let hues = drawn.compactMap { point -> Double? in
            let linear = context.resolveLinearSRGB(point.color)
            let light = SIMD3<Double>(SIMD3<Float>(linear.x, linear.y, linear.z))
            return linear.w > 0 ? PerceptualColor(gamut: .sRGB, linear: light, alpha: Double(linear.w)).oklch.hue : nil
        }
        let hue: Double = hues.first ?? 0
        let placed = drawn.enumerated().map { index, point in
            let phase = context.time * Double(speed) + Double(index)
            return shader_color_point(position: point.position + point.drift * SIMD2(Float(sin(phase)), Float(cos(phase))))
        }
        let layer = Color_field_layer(
            falloff: min(falloff.nonnegative, 64), grain: grain.unit, hue: Float(Angle(degrees: hue).radians), seed: metal_seed_parameters(seed: Int32(bitPattern: seed), period: 0, stream: Self.self))
        return (EffectsLayout.shader_color_field(layer: layer, points: UInt32(placed.count)), placed, drawn.map { point in context.resolveRGBA(point.color) })
    }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let field = field(in: context)
        return EffectDraw(BackdropFunction.colorField, field.record, payload: Data(elements: field.points), colors: field.colors)
    }

    public func encode(
        source _: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(to: destination, into: &graph, context: context) }

    public func encode(to output: any MTLTexture, into graph: inout PassGraph, context: EffectContext = .idle) throws(RenderingError) {
        let field = field(in: context)
        let space = context.destination.stored(in: output.pixelFormat).linear
        try RenderingError.require(context.destination.stored(in: output.pixelFormat) == space, .pixelFormat(output.pixelFormat))
        let entries = zip(field.points, field.colors).flatMap { point, color in [SIMD4(point.position.x, point.position.y, 0, 0), EffectContext.convertLinearDisplayP3(color, to: space)] }
        let passes = try field.record.layer.passes(through: ImageColorTable(entries, on: graph.commandQueue.device), into: output)
        try EffectLibrary.encode(passes, into: &graph, label: "Effects.ColorField")
    }
}

@MemberwiseInit(.public) public struct Girih: BackgroundEffect {
    public enum Tiling: Equatable, CaseIterable, Sendable {
        case square
        case hexagonal
        case triangular

        fileprivate var sides: UInt32 {
            switch self {
            case .square: 4
            case .hexagonal: 6
            case .triangular: 3
            }
        }
    }

    public var tiling: Tiling = .hexagonal
    public var size: Float = 64
    public var contactAngle: Angle = .degrees(30)
    public var width: Float = 0.085
    public var gap: Float = 0.045
    public var weave: Float = 0.8
    public var relief: Float = 0.4
    public var ground: Color = .black
    public var upper: Color = .orange.opacity(0.82)
    public var lower: Color = .teal.opacity(0.7)

    public var authoredColors: Set<Color> { [ground, upper, lower] }

    private var record: EffectsLayout.shader_girih {
        EffectsLayout.shader_girih(
            size: max(size, 1), contact: min(max(Float(contactAngle.radians), 0.08), 0.48 * .pi), width: min(max(width, 0), 0.4), gap: min(max(gap, 0), 0.4), weave: weave.unit, relief: max(relief, 0),
            sides: tiling.sides)
    }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw { EffectDraw(BackdropFunction.girih, record, colors: [ground, upper, lower].map(context.resolveRGBA)) }

    public func encodeRelief(to output: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
        let frame = shader_effect_frame(pixel: 1, encoding: .linear_srgb, size: Int32(MemoryLayout<EffectsLayout.shader_girih>.size))
        try EffectLibrary.encode([EffectLibrary.pass("girih_relief", textures: [output], buffers: [.value(frame), .value(record)])], into: &graph, label: "Girih relief")
    }
}

@MemberwiseInit(.public) public struct StudioSweep: BackgroundEffect {
    public var horizon: Float = 0.55
    public var curve: Float = 0.16
    public var pool: SIMD2<Float> = SIMD2(0.52, 0.66)
    public var radius: Float = 0.48
    public var contact: Float = 0.23
    public var wall: Color = .gray
    public var floor: Color = .white.opacity(0.9)
    public var contactFlattening: Float = 3.2
    public var contactSpread: Float = 0.12
    public var poolBlend: Float = 0.35
    public var grain: Float = 1

    public var authoredColors: Set<Color> { [wall, floor] }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let record = EffectsLayout.shader_studio(
            pool: pool, horizon: horizon, curve: curve.positive, radius: radius.positive, contact: contact.unit, flattening: contactFlattening.positive, spread: contactSpread.positive,
            blend: poolBlend.unit, grain: grain.unit)
        return EffectDraw(BackdropFunction.studio, record, colors: [wall, floor].map(context.resolveRGBA))
    }
}

@MemberwiseInit(.public) public struct Aurora: BackgroundEffect {
    public var speed: Float = 0.24
    public var altitude: Float = 0.67
    public var height: Float = 0.19
    public var folds: Float = 3.8
    public var intensity: Float = 0.6
    public var sky: Color = .black
    public var lower: Color = .mint
    public var upper: Color = .indigo
    public var seed: UInt32 = 0
    public var curtains: Int = 4
    public var spacing: Float = 0.06
    public var noise: Float = 0.19
    public var ripple: Float = 0.02
    public var hem: ClosedRange<Float> = -0.008...0.012
    public var drift: Float = 0.23
    public var attenuation: Float = 0.55
    public var rippleRate: Float = 1.27
    public var flow: Float = 0.21
    public var rays: Float = 6
    public var rayDepth: Float = 0.88
    public var octaves: WarpEffect.Octaves = .init(detail: 2, roughness: 0.52, lacunarity: 2.13)

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [sky, lower, upper] }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let record = EffectsLayout.shader_aurora(
            altitude: altitude, height: height.positive, folds: max(folds, 0), intensity: max(intensity, 0), phase: context.loop(speed), seed: seed,
            hem: SIMD2(hem.lowerBound, max(hem.lowerBound + 0.0001, hem.upperBound)), spacing: max(spacing, 0), noise: max(noise, 0), ripple: max(ripple, 0), ripple_rate: max(rippleRate, 0),
            drift: drift, flow: max(flow, 0), attenuation: max(attenuation, 0), rays: max(rays, 0), ray_depth: rayDepth.unit, curtains: UInt32(min(max(curtains, 1), Int(shader_most_curtains))),
            octaves: octaves.layout)
        return EffectDraw(BackdropFunction.aurora, record, colors: [sky, lower, upper].map(context.resolveRGBA))
    }
}

@MemberwiseInit(.public) public struct Silk: BackgroundEffect {
    @MemberwiseInit(.public) public struct Bends: Equatable, Sendable {
        public var depth: Float
        public var rate: Float
        public var drift: Float
    }

    public var scale: Float = 8
    public var angle: Angle = .degrees(22)
    public var folds: Float = 0.4
    public var speed: Float = 0.16
    public var sheen: Float = 0.55
    public var highlight: Float = 0.42
    public var shadow: Color = .indigo.opacity(0.8)
    public var light: Color = .blue.opacity(0.92)
    public var seed: UInt32 = 0
    public var lightDirection: SIMD3<Float> = SIMD3(-0.32, -0.22, 0.91)
    public var lightRadius: Angle = .radians(0.45)
    public var wide: Bends = Bends(depth: 0.36, rate: 1.6, drift: 0.19)
    public var narrow: Bends = Bends(depth: 1.7, rate: 3.2, drift: 0.15)
    public var roughness: Float = 0.41
    public var anisotropy: Float = 0.68
    public var ambient: Float = 0.76
    public var highlightLimit: Float = 0.55
    public var contrast: Float = 0.8

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [shadow, light] }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let record = EffectsLayout.shader_silk(
            lamp: SIMD4(lightDirection, min(max(Float(lightRadius.radians), 0), .pi / 2)), scale: scale.positive, angle: Float(angle.radians), folds: max(folds, 0), sheen: sheen.unit,
            highlight: max(highlight, 0), phase: context.loop(speed), seed: seed, wide_depth: max(wide.depth, 0), wide_bends: max(wide.rate, 0), wide_drift: max(wide.drift, 0),
            narrow_depth: max(narrow.depth, 0), narrow_bends: max(narrow.rate, 0), narrow_drift: max(narrow.drift, 0), roughness: roughness.unit, anisotropy: min(max(anisotropy, -1), 1),
            ambient: max(ambient, 0), limit: max(highlightLimit, 0), contrast: contrast.unit)
        return EffectDraw(BackdropFunction.silk, record, colors: [shadow, light].map(context.resolveRGBA))
    }
}

@MemberwiseInit(.public) public struct LightThreads: BackgroundEffect {
    public var count: Int = 24
    public var spread: Float = 0.44
    public var amplitude: Float = 0.12
    public var speed: Float = 0.35
    public var width: Float = 0.0018
    public var center: Float = 0.53
    public var intensity: Float = 0.66
    public var ground: Color = .black
    public var lower: Color = .teal
    public var upper: Color = .mint
    public var seed: UInt32 = 0
    public var sway: Float = 0.18
    public var core: Float = 0.72
    public var halo: Float = 0.17
    public var haloWidth: Float = 4
    public var ripple: Float = 7
    public var stagger: Float = 0.73
    public var first: SIMD2<Float> = SIMD2(2.6, 0.33)
    public var last: SIMD2<Float> = SIMD2(3.1, 0.29)

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [ground, lower, upper] }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let record = EffectsLayout.shader_threads(
            spread: max(spread, 0), amplitude: amplitude, width: width.positive, center: center, intensity: max(intensity, 0), phase: context.loop(speed),
            strands: UInt32(min(max(count, 1), Int(shader_most_strands))), seed: seed, sway: sway, ripple: max(ripple, 0), stagger: stagger, core: max(core, 0), halo: max(halo, 0),
            halo_width: haloWidth.positive, first_bends: max(first.x, 0), first_drift: max(first.y, 0), last_bends: max(last.x, 0), last_drift: max(last.y, 0))
        return EffectDraw(BackdropFunction.lightThreads, record, colors: [ground, lower, upper].map(context.resolveRGBA))
    }
}

@MemberwiseInit(.public) public struct HexPulse: BackgroundEffect, FiniteSurfaceEffect {
    @MemberwiseInit(.public) public struct Pulse: Equatable, Sendable {
        public var origin: SIMD2<Float>
        public var time: Double
        public var strength: Float = 1
    }

    public var size: Float = 26
    public var events: [Pulse] = []
    public var pointerStrength: Float = 0
    public var speed: Float = 12
    public var decay: Float = 0.45
    public var gap: Float = 1
    public var restingGlow: Float = 0.06
    public var ground: Color = .black
    public var active: Color = .cyan
    public var attack: Float = 0

    public var drivers: EffectDriver { EffectDriver(events.isEmpty ? [] : [.clock]).union(pointerStrength > 0 ? .hover : []) }
    public var authoredColors: Set<Color> { [ground, active] }

    private func window(of pulse: Pulse, in extent: CGSize) -> Range<Double>? {
        let dx = max(abs(Double(pulse.origin.x)), abs(1 - Double(pulse.origin.x))) * Double(extent.width)
        let dy = max(abs(Double(pulse.origin.y)), abs(1 - Double(pulse.origin.y))) * Double(extent.height)
        let far = SIMD2(dx, dy) * (1 / Double(max(1, size)))
        let rings = max(far.x * 2 / 3, far.x / 3 + far.y / 3.0.squareRoot()) + 2
        let flight = rings / Double(speed.positive)
        let tail = Double(decay.positive) * log(max(1, Double(pulse.strength) * 256))
        let end = pulse.time + flight + Double(max(0, attack)) + tail
        let isPlaced = pulse.origin.x.isFinite && pulse.origin.y.isFinite && pulse.strength.isFinite && pulse.strength > 0
        return isPlaced && pulse.time.isFinite && end.isFinite && end > pulse.time ? pulse.time..<end : nil
    }

    internal func animationWindows(in size: CGSize, budget _: EffectBudget) -> [Range<Double>]? { events.compactMap { pulse in window(of: pulse, in: size) } }

    public func draw(in extent: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let place = context.interaction.normalizedLocation
        let strength = pointerStrength * Float(context.interaction.presence)
        let pointer = strength > 0 ? [Pulse(origin: SIMD2(Float(place.x), Float(place.y)), time: context.time - Double(attack.nonnegative), strength: strength)] : []
        let live = events.filter { pulse in window(of: pulse, in: extent)?.contains(context.time) == true }
        let waves = (pointer + live).suffix(Int(shader_most_hex_waves)).map { pulse in
            shader_hex_wave(origin: pulse.origin, elapsed: Float(context.time - pulse.time), strength: max(pulse.strength, 0))
        }
        let record = EffectsLayout.shader_hex_pulse(
            size: max(size, 1), speed: speed.positive, decay: decay.positive, gap: max(gap, 0), resting: restingGlow.unit, waves: UInt32(waves.count), attack: max(attack, 0))
        return EffectDraw(BackdropFunction.hexPulse, record, payload: Data(elements: waves), colors: [ground, active].map(context.resolveRGBA))
    }
}

@MemberwiseInit(.public) public struct Truchet: BackgroundEffect {
    public var cell: Float = 44
    public var width: Float = 0.115
    public var phase: Float = 0
    public var speed: Float = 0.16
    public var bands: UInt8 = 3
    public var ground: Color = .black
    public var path: Color = .orange
    public var crossings: Float = 0.2
    public var weaveGap: Float = 0.03
    public var seed: UInt32 = 0
    public var bandContrast: Float = 0.24
    public var bevel: Float = 0.15
    public var lip: Float = 0.22

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [ground, path] }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let travel = Double(phase) - context.time * Double(speed)
        let record = EffectsLayout.shader_truchet(
            cell: max(cell, 1), width: min(max(width, 0), 0.3), phase: Float(travel - travel.rounded(.down)), bands: Float(bands), crossings: crossings.unit, gap: min(max(weaveGap, 0), 0.25),
            seed: seed, contrast: min(max(bandContrast, 0), 0.5), bevel: max(bevel, 0), lip: lip.unit)
        return EffectDraw(BackdropFunction.truchet, record, colors: [ground, path].map(context.resolveRGBA))
    }
}

@MemberwiseInit(.public) public struct LayeredRidges: BackgroundEffect {
    public var layers: Int = 7
    public var roughness: Float = 0.52
    public var haze: Float = 1.368
    public var frequency: Float = 1.65
    public var sunHeight: Float = 0.55
    public var drift: Float = 0.025
    public var sky: Color = .blue.opacity(0.8)
    public var terrain: Color = .indigo
    public var seed: UInt32 = 0
    public var horizon: Float = 0.83
    public var skyRise: Float = 0.39
    public var relief: Float = 0.22
    public var parallax: Float = 2.7
    public var shade: Float = 0.48
    public var crestWidth: Float = 0.012
    public var crestGain: Float = 0.22

    public var drivers: EffectDriver { drift != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [sky, terrain] }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let record = EffectsLayout.shader_ridges(
            roughness: roughness.unit, haze: max(haze, 0), frequency: frequency.positive, sun: max(sunHeight, 0), travel: Float(context.time * Double(drift)),
            layers: UInt32(min(max(layers, 1), Int(shader_most_ridges))), seed: seed, horizon: horizon, rise: skyRise, relief: max(relief, 0), parallax: max(parallax, 0), shade: shade.unit,
            crest_width: max(crestWidth, 0), crest_gain: max(crestGain, 0))
        return EffectDraw(BackdropFunction.layeredRidges, record, colors: [sky, terrain].map(context.resolveRGBA))
    }
}

private struct BackdropSurface<Backdrop: BackgroundEffect>: FiniteSurfaceEffect {
    let effect: Backdrop
    let configuration: MetalSurfaceConfiguration

    var drivers: EffectDriver { effect.drivers }
    var authoredColors: Set<Color> { effect.authoredColors }

    func animationWindows(in size: CGSize, budget: EffectBudget) -> [Range<Double>]? { (effect as? any FiniteSurfaceEffect)?.animationWindows(in: size, budget: budget) }

    func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] {
        [
            .surface(configuration: configuration, cadence: drivers.contains(.clock) ? .display : .demand, pipelines: effect.pipelines) { graph, drawable, _, _, live, _, _ throws(RenderingError) in
                try effect.encode(to: drawable.texture, into: &graph, context: live)
            }
        ]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Float {
    fileprivate var unit: Self { Swift.min(Swift.max(self, 0), 1) }
    fileprivate var positive: Self { Swift.max(self, 0.0001) }
    fileprivate var nonnegative: Self { Swift.max(self, 0) }
}

extension EffectContext {
    fileprivate func loop(_ speed: Float) -> Float {
        let turns = time * Double(speed) / (2 * .pi)
        return Float(turns - turns.rounded(.down))
    }
}

extension BackgroundEffect {
    fileprivate var pipelines: Set<EffectLibrary.Pipeline> {
        let function = draw(in: CGSize(width: 1, height: 1), context: .idle, budget: .full).function.name
        return function == BackdropFunction.colorField.name ? [] : [.compute("image_\(function)")]
    }

    public func encode(to output: any MTLTexture, into graph: inout PassGraph, context: EffectContext = .idle) throws(RenderingError) {
        try draw(in: context.size(of: output), context: context, budget: .full).encode(source: nil, destination: output, context: context, into: &graph)
    }

    @MainActor public func view(configuration: MetalSurfaceConfiguration = .init()) -> some View {
        Color.clear.surfaceEffect(BackdropSurface(effect: self, configuration: configuration.with { $0.drawableAccess = .shaderReadWrite }))
    }
}

extension SurfaceEffect where Self == PointGradient { public static var pointGradient: Self { Self() } }

extension SurfaceEffect where Self == Girih { public static var girih: Self { Self() } }

extension SurfaceEffect where Self == StudioSweep { public static var studioSweep: Self { Self() } }

extension SurfaceEffect where Self == Aurora { public static var aurora: Self { Self() } }

extension SurfaceEffect where Self == Silk { public static var silk: Self { Self() } }

extension SurfaceEffect where Self == LightThreads { public static var lightThreads: Self { Self() } }

extension SurfaceEffect where Self == HexPulse { public static var hexPulse: Self { Self() } }

extension SurfaceEffect where Self == Truchet { public static var truchet: Self { Self() } }

extension SurfaceEffect where Self == LayeredRidges { public static var layeredRidges: Self { Self() } }
