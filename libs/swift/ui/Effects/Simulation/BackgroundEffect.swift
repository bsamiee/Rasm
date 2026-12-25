internal import Color
internal import EffectsLayout
public import Foundation
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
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
    var generator: String { "generated_\(rawValue)" }
}

public protocol BackgroundEffect: DrawnEffect { var generator: String { get } }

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

    public var generator: String { BackdropFunction.colorField.generator }
    public var drivers: EffectDriver { speed != 0 && points.contains { point in point.drift != .zero } ? .clock : [] }
    public var authoredColors: Set<Color> { Set(points.map(\.color)) }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let drawn = points.prefix(64)
        let tones = drawn.map { point in
            let linear = context.resolveLinearSRGB(point.color)
            return PerceptualColor(gamut: .sRGB, linear: SIMD3(Double(linear.x), Double(linear.y), Double(linear.z)), alpha: Double(linear.w)).oklch
        }
        let hue = tones.lazy.filter { $0.alpha > 0 }.compactMap(\.hue).first ?? 0
        let items = zip(drawn, tones).enumerated().map { index, placed in
            let (point, tone) = placed
            let phase = context.time * Double(speed) + Double(index)
            return ColorPointRecord(
                position: point.position + point.drift * SIMD2(Float(sin(phase)), Float(cos(phase))), lightness: Float(tone.lightness), chroma: Float(tone.chroma),
                turn: Float(Angle(degrees: ((tone.hue ?? hue) - hue).remainder(dividingBy: 360)).radians), opacity: Float(tone.alpha))
        }
        let record = ColorFieldRecord(falloff: min(max(falloff, 0), 64), grain: grain.unit, hue: Float(Angle(degrees: hue).radians), points: UInt32(items.count), seed: seed)
        return EffectDraw(BackdropFunction.colorField, record, payload: Data(elements: items))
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

    public var generator: String { BackdropFunction.girih.generator }
    public var authoredColors: Set<Color> { [ground, upper, lower] }

    private func record(ground: SIMD4<Float> = .zero, upper: SIMD4<Float> = .zero, lower: SIMD4<Float> = .zero) -> GirihRecord {
        GirihRecord(
            ground: ground, upper: upper, lower: lower, size: max(size, 1), contact: min(max(Float(contactAngle.radians), 0.08), 0.48 * .pi), width: min(max(width, 0), 0.4),
            gap: min(max(gap, 0), 0.4), weave: weave.unit, relief: max(relief, 0), sides: tiling.sides)
    }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        EffectDraw(BackdropFunction.girih, record(ground: context.resolveLinearSRGB(ground), upper: context.resolveLinearSRGB(upper), lower: context.resolveLinearSRGB(lower)))
    }

    public func encodeRelief(to output: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
        try output.validateField(inputs: [], device: graph.commandQueue.device)
        let frame = EffectFrameRecord(pixel: 1, encoding: .linearSRGB, size: Int32(MemoryLayout<GirihRecord>.size))
        try EffectLibrary.encode([EffectLibrary.pass("girih_relief", textures: [output], buffers: [.value(frame), .value(record())])], into: &graph, label: "Girih relief")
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

    public var generator: String { BackdropFunction.studio.generator }
    public var authoredColors: Set<Color> { [wall, floor] }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let record = StudioRecord(
            wall: context.resolveLinearSRGB(wall), floor: context.resolveLinearSRGB(floor), pool: pool, horizon: horizon, curve: curve.positive, radius: radius.positive, contact: contact.unit,
            flattening: contactFlattening.positive, spread: contactSpread.positive, blend: poolBlend.unit, grain: grain.unit)
        return EffectDraw(BackdropFunction.studio, record)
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

    public var generator: String { BackdropFunction.aurora.generator }
    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [sky, lower, upper] }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let record = AuroraRecord(
            sky: context.resolveLinearSRGB(sky), lower: context.resolveLinearSRGB(lower), upper: context.resolveLinearSRGB(upper), altitude: altitude, height: height.positive, folds: max(folds, 0),
            intensity: max(intensity, 0), phase: context.travel(speed), seed: seed, hem: SIMD2(hem.lowerBound, max(hem.lowerBound + 0.0001, hem.upperBound)), spacing: max(spacing, 0),
            noise: max(noise, 0), ripple: max(ripple, 0), drift: drift, attenuation: max(attenuation, 0), curtains: UInt32(min(max(curtains, 1), 12)))
        return EffectDraw(BackdropFunction.aurora, record)
    }
}

@MemberwiseInit(.public) public struct Silk: BackgroundEffect {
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
    public var foldNoise: SIMD2<Float> = SIMD2(0.36, 1.7)
    public var roughness: Float = 0.41
    public var anisotropy: Float = 0.68
    public var ambient: Float = 0.76
    public var highlightLimit: Float = 0.55

    public var generator: String { BackdropFunction.silk.generator }
    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [shadow, light] }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let record = SilkRecord(
            shadow: context.resolveLinearSRGB(shadow), light: context.resolveLinearSRGB(light), scale: scale.positive, angle: Float(angle.radians), folds: max(folds, 0), sheen: sheen.unit,
            highlight: max(highlight, 0), phase: context.travel(speed), seed: seed, lamp: SIMD4(lightDirection.x, lightDirection.y, lightDirection.z, min(max(Float(lightRadius.radians), 0), .pi / 2)),
            noise: foldNoise, roughness: roughness.unit, anisotropy: min(max(anisotropy, -1), 1), ambient: max(ambient, 0), limit: max(highlightLimit, 0))
        return EffectDraw(BackdropFunction.silk, record)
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

    public var generator: String { BackdropFunction.lightThreads.generator }
    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [ground, lower, upper] }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let record = ThreadsRecord(
            ground: context.resolveLinearSRGB(ground), lower: context.resolveLinearSRGB(lower), upper: context.resolveLinearSRGB(upper), spread: max(spread, 0), amplitude: amplitude,
            width: width.positive, center: center, intensity: max(intensity, 0), phase: context.travel(speed), strands: UInt32(min(max(count, 1), 64)), seed: seed, sway: sway, core: max(core, 0),
            halo: max(halo, 0), haloWidth: haloWidth.positive)
        return EffectDraw(BackdropFunction.lightThreads, record)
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

    public var generator: String { BackdropFunction.hexPulse.generator }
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
        let pointer = strength > 0 ? [Pulse(origin: SIMD2(Float(place.x), Float(place.y)), time: context.time - Double(max(attack, 0)), strength: strength)] : []
        let live = events.filter { pulse in window(of: pulse, in: extent)?.contains(context.time) == true }
        let waves = (pointer + live).suffix(64).map { pulse in HexWaveRecord(origin: pulse.origin, elapsed: Float(context.time - pulse.time), strength: max(pulse.strength, 0)) }
        let record = HexPulseRecord(
            ground: context.resolveLinearSRGB(ground), active: context.resolveLinearSRGB(active), size: max(size, 1), speed: speed.positive, decay: decay.positive, gap: max(gap, 0),
            resting: restingGlow.unit, waves: UInt32(waves.count), attack: max(attack, 0))
        return EffectDraw(BackdropFunction.hexPulse, record, payload: Data(elements: waves))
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

    public var generator: String { BackdropFunction.truchet.generator }
    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [ground, path] }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let travel = Double(phase) - context.time * Double(speed)
        let record = TruchetRecord(
            ground: context.resolveLinearSRGB(ground), path: context.resolveLinearSRGB(path), cell: max(cell, 1), width: min(max(width, 0), 0.3), phase: Float(travel - travel.rounded(.down)),
            bands: Float(bands), crossings: crossings.unit, gap: min(max(weaveGap, 0), 0.25), seed: seed, contrast: min(max(bandContrast, 0), 0.5), bevel: max(bevel, 0))
        return EffectDraw(BackdropFunction.truchet, record)
    }
}

@MemberwiseInit(.public) public struct LayeredRidges: BackgroundEffect {
    public var layers: Int = 7
    public var roughness: Float = 0.52
    public var haze: Float = 1.9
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

    public var generator: String { BackdropFunction.layeredRidges.generator }
    public var drivers: EffectDriver { drift != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [sky, terrain] }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let record = RidgesRecord(
            sky: context.resolveLinearSRGB(sky), terrain: context.resolveLinearSRGB(terrain), roughness: roughness.unit, haze: max(haze, 0), frequency: frequency.positive, sun: max(sunHeight, 0),
            travel: context.travel(drift), layers: UInt32(min(max(layers, 1), 16)), seed: seed, horizon: horizon, rise: skyRise, relief: max(relief, 0), parallax: max(parallax, 0), shade: shade.unit,
            crestWidth: max(crestWidth, 0), crestGain: max(crestGain, 0))
        return EffectDraw(BackdropFunction.layeredRidges, record)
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
            .surface(configuration: configuration, cadence: drivers.contains(.clock) ? .display : .demand, pipelines: [.compute(effect.generator)]) {
                graph, drawable, _, _, live, _, _ throws(RenderingError) in try effect.encode(to: drawable.texture, into: &graph, context: live)
            }
        ]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Float {
    fileprivate var unit: Self { Swift.min(Swift.max(self, 0), 1) }
    fileprivate var positive: Self { Swift.max(self, 0.0001) }
}

extension EffectContext { fileprivate func travel(_ speed: Float) -> Float { Float(time * Double(speed)) } }

extension BackgroundEffect {
    public func encode(to output: any MTLTexture, into graph: inout PassGraph, context: EffectContext = .idle) throws(RenderingError) {
        try output.validateField(inputs: [], device: graph.commandQueue.device)
        let record = draw(in: context.size(of: output), context: context, budget: .full).record
        let frame = EffectFrameRecord(context, in: output.pixelFormat, size: record.count)
        try EffectLibrary.encode([EffectLibrary.pass(generator, textures: [output], buffers: [.value(frame), .bytes(Array(record), accesses: [])])], into: &graph, label: "Effects.\(generator)")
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
