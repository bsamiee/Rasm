internal import Color
internal import EffectsLayout
public import Foundation
internal import Interface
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

public enum BackgroundEffect: DrawnEffect, FiniteSurfaceEffect {
    public enum Tiling: Equatable, Sendable {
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

    public struct ColorPoint: Equatable, Sendable {
        public var position: SIMD2<Float>
        public var drift: SIMD2<Float>
        public var color: Color

        public init(position: SIMD2<Float>, color: Color, drift: SIMD2<Float> = .zero) {
            self.position = position
            self.drift = drift
            self.color = color
        }
    }

    public struct Girih: Equatable, Sendable {
        public var tiling: Tiling
        public var size: Float
        public var contactAngle: Angle
        public var width: Float
        public var gap: Float
        public var weave: Float
        public var relief: Float

        public init(tiling: Tiling = .hexagonal, size: Float = 64, contactAngle: Angle = .degrees(30), width: Float = 0.085, gap: Float = 0.045, weave: Float = 0.8, relief: Float = 0.4) {
            self.tiling = tiling
            self.size = size
            self.contactAngle = contactAngle
            self.width = width
            self.gap = gap
            self.weave = weave
            self.relief = relief
        }

        fileprivate func record(ground: SIMD4<Float> = .zero, upper: SIMD4<Float> = .zero, lower: SIMD4<Float> = .zero) -> GirihRecord {
            GirihRecord(
                ground: ground, upper: upper, lower: lower, size: max(size, 1), contact: min(max(Float(contactAngle.radians), 0.08), 0.48 * .pi), width: min(max(width, 0), 0.4),
                gap: min(max(gap, 0), 0.4), weave: min(max(weave, 0), 1), relief: max(relief, 0), sides: tiling.sides)
        }

        public func encodeRelief(to output: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
            try output.validateField(inputs: [], device: graph.commandQueue.device)
            let frame = EffectFrameRecord(pixel: 1, encoding: .linearSRGB, size: Int32(MemoryLayout<GirihRecord>.size))
            try EffectLibrary.encode([EffectLibrary.pass("girih_relief", textures: [output], buffers: [.value(frame), .value(record())])], into: &graph, label: "Girih relief")
        }
    }

    public struct Pulse: Equatable, Sendable {
        public var origin: SIMD2<Float>
        public var time: Double
        public var strength: Float

        public init(origin: SIMD2<Float>, time: Double, strength: Float = 1) {
            self.origin = origin
            self.time = time
            self.strength = strength
        }

        fileprivate func window(in extent: CGSize, cell: Float, speed: Float, decay: Float, attack: Float) -> Range<Double>? {
            let dx = max(abs(Double(origin.x)), abs(1 - Double(origin.x))) * Double(extent.width)
            let dy = max(abs(Double(origin.y)), abs(1 - Double(origin.y))) * Double(extent.height)
            let far = SIMD2(dx, dy) * (1 / Double(max(1, cell)))
            let rings = max(far.x * 2 / 3, far.x / 3 + far.y / 3.0.squareRoot()) + 2
            let flight = rings / Double(max(speed, 0.0001))
            let tail = Double(max(decay, 0.0001)) * log(max(1, Double(strength) * 256))
            let end = time + flight + Double(max(0, attack)) + tail
            return time.isFinite && end.isFinite && end > time && strength.isFinite && strength > 0 && origin.x.isFinite && origin.y.isFinite ? time..<end : nil
        }
    }

    case colorField(
        points: [ColorPoint] = [.init(position: SIMD2(0.18, 0.2), color: .clear), .init(position: SIMD2(0.84, 0.74), color: .teal.opacity(0.48))], falloff: Float = 3.2, speed: Float = 0,
        grain: Float = 1, seed: UInt32 = 0)
    case girih(Girih = .init(), ground: Color = .black, upper: Color = .orange.opacity(0.82), lower: Color = .teal.opacity(0.7))
    case studio(
        horizon: Float = 0.55, curve: Float = 0.16, pool: SIMD2<Float> = SIMD2(0.52, 0.66), radius: Float = 0.48, contact: Float = 0.23, wall: Color = .gray, floor: Color = .white.opacity(0.9),
        contactFlattening: Float = 3.2, contactSpread: Float = 0.12, poolBlend: Float = 0.35, grain: Float = 1)
    case aurora(
        speed: Float = 0.24, altitude: Float = 0.67, height: Float = 0.19, folds: Float = 3.8, intensity: Float = 0.6, sky: Color = .black, lower: Color = .mint, upper: Color = .indigo,
        seed: UInt32 = 0, curtains: Int = 4, spacing: Float = 0.06, noise: Float = 0.19, ripple: Float = 0.02, hem: ClosedRange<Float> = -0.008...0.012, drift: Float = 0.23, attenuation: Float = 0.55)
    case silk(
        scale: Float = 8, angle: Angle = .degrees(22), folds: Float = 0.4, speed: Float = 0.16, sheen: Float = 0.55, highlight: Float = 0.42, shadow: Color = .indigo.opacity(0.8),
        light: Color = .blue.opacity(0.92), seed: UInt32 = 0, lightDirection: SIMD3<Float> = SIMD3(-0.32, -0.22, 0.91), lightRadius: Angle = .radians(0.45), foldNoise: SIMD2<Float> = SIMD2(0.36, 1.7),
        roughness: Float = 0.41, anisotropy: Float = 0.68, ambient: Float = 0.76, highlightLimit: Float = 0.55)
    case threads(
        count: Int = 24, spread: Float = 0.44, amplitude: Float = 0.12, speed: Float = 0.35, width: Float = 0.0018, center: Float = 0.53, intensity: Float = 0.66, ground: Color = .black,
        lower: Color = .teal, upper: Color = .mint, seed: UInt32 = 0, sway: Float = 0.18, core: Float = 0.72, halo: Float = 0.17, haloWidth: Float = 4)
    case hexPulse(
        size: Float = 26, events: [Pulse] = [], pointerStrength: Float = 0, speed: Float = 12, decay: Float = 0.45, gap: Float = 1, restingGlow: Float = 0.06, ground: Color = .black,
        active: Color = .cyan, attack: Float = 0)
    case truchet(
        cell: Float = 44, width: Float = 0.115, phase: Float = 0, speed: Float = 0.16, bands: UInt8 = 3, ground: Color = .black, path: Color = .orange, crossings: Float = 0.2, weaveGap: Float = 0.03,
        seed: UInt32 = 0, bandContrast: Float = 0.24, bevel: Float = 0.15)
    case layeredRidges(
        layers: Int = 7, roughness: Float = 0.52, haze: Float = 1.9, frequency: Float = 1.65, sunHeight: Float = 0.55, drift: Float = 0.025, sky: Color = .blue.opacity(0.8), terrain: Color = .indigo,
        seed: UInt32 = 0, horizon: Float = 0.83, skyRise: Float = 0.39, relief: Float = 0.22, parallax: Float = 2.7, shade: Float = 0.48, crestWidth: Float = 0.012, crestGain: Float = 0.22)

    public var drivers: EffectDriver {
        switch self {
        case .colorField(let points, _, let speed, _, _) where speed != 0 && points.contains(where: { $0.drift != .zero }): .clock
        case .aurora(let speed, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _) where speed != 0: .clock
        case .silk(_, _, _, let speed, _, _, _, _, _, _, _, _, _, _, _, _) where speed != 0: .clock
        case .threads(_, _, _, let speed, _, _, _, _, _, _, _, _, _, _, _) where speed != 0: .clock
        case .hexPulse(_, let events, let pointer, _, _, _, _, _, _, _): EffectDriver(events.isEmpty ? [] : [.clock]).union(pointer > 0 ? .hover : [])
        case .truchet(_, _, _, let speed, _, _, _, _, _, _, _, _) where speed != 0: .clock
        case .layeredRidges(_, _, _, _, _, let drift, _, _, _, _, _, _, _, _, _, _) where drift != 0: .clock
        case .colorField, .girih, .studio, .aurora, .silk, .threads, .truchet, .layeredRidges: []
        }
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .colorField(let points, _, _, _, _): Set(points.map(\.color))
        case .girih(_, let ground, let upper, let lower), .aurora(_, _, _, _, _, let ground, let lower, let upper, _, _, _, _, _, _, _, _),
            .threads(_, _, _, _, _, _, _, let ground, let lower, let upper, _, _, _, _, _):
            [ground, upper, lower]
        case .studio(_, _, _, _, _, let first, let second, _, _, _, _), .silk(_, _, _, _, _, _, let first, let second, _, _, _, _, _, _, _, _),
            .hexPulse(_, _, _, _, _, _, _, let first, let second, _), .truchet(_, _, _, _, _, let first, let second, _, _, _, _, _),
            .layeredRidges(_, _, _, _, _, _, let first, let second, _, _, _, _, _, _, _, _):
            [first, second]
        }
    }

    fileprivate var function: BackdropFunction {
        switch self {
        case .colorField: .colorField
        case .girih: .girih
        case .studio: .studio
        case .aurora: .aurora
        case .silk: .silk
        case .threads: .lightThreads
        case .hexPulse: .hexPulse
        case .truchet: .truchet
        case .layeredRidges: .layeredRidges
        }
    }

    internal func animationWindows(in size: CGSize, budget _: EffectBudget) -> [Range<Double>]? {
        switch self {
        case .hexPulse(let cell, let events, _, let speed, let decay, _, _, _, _, let attack): events.compactMap { $0.window(in: size, cell: cell, speed: speed, decay: decay, attack: attack) }
        case .colorField, .girih, .studio, .aurora, .silk, .threads, .truchet, .layeredRidges: nil
        }
    }

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let least: Float = 0.0001
        let color = context.resolveLinearSRGB
        let unit: (Float) -> Float = { value in min(max(value, 0), 1) }
        let turned: (Float) -> Float = { speed in Float(context.time * Double(speed)) }
        switch self {
        case .colorField(let points, let falloff, let speed, let grain, let seed):
            let tones = points.map { point in
                let linear = color(point.color)
                return PerceptualColor(gamut: .sRGB, linear: SIMD3(Double(linear.x), Double(linear.y), Double(linear.z)), alpha: Double(linear.w)).oklch
            }
            let hue = tones.lazy.filter { $0.alpha > 0 }.compactMap(\.hue).first ?? 0
            let items = zip(points, tones).enumerated().map { index, placed in
                let (point, tone) = placed
                let phase = context.time * Double(speed) + Double(index)
                return ColorPointRecord(
                    position: point.position + point.drift * SIMD2(Float(sin(phase)), Float(cos(phase))), lightness: Float(tone.lightness), chroma: Float(tone.chroma),
                    turn: Float(Angle(degrees: ((tone.hue ?? hue) - hue).remainder(dividingBy: 360)).radians), opacity: Float(tone.alpha))
            }
            let record = ColorFieldRecord(falloff: min(max(falloff, 0), 64), grain: unit(grain), hue: Float(Angle(degrees: hue).radians), points: UInt32(items.count), seed: seed)
            return EffectDraw(function, record, payload: Data(elements: items))
        case .girih(let girih, let ground, let upper, let lower): return EffectDraw(function, girih.record(ground: color(ground), upper: color(upper), lower: color(lower)))
        case .studio(let horizon, let curve, let pool, let radius, let contact, let wall, let floor, let flattening, let spread, let blend, let grain):
            return EffectDraw(
                function,
                StudioRecord(
                    wall: color(wall), floor: color(floor), pool: pool, horizon: horizon, curve: max(curve, least), radius: max(radius, least), contact: unit(contact),
                    flattening: max(flattening, least), spread: max(spread, least), blend: unit(blend), grain: unit(grain)))
        case .aurora(
            let speed, let altitude, let height, let folds, let intensity, let sky, let lower, let upper, let seed, let curtains, let spacing, let noise, let ripple, let hem, let drift,
            let attenuation):
            let record = AuroraRecord(
                sky: color(sky), lower: color(lower), upper: color(upper), altitude: altitude, height: max(height, least), folds: max(folds, 0), intensity: max(intensity, 0), phase: turned(speed),
                seed: seed, hem: SIMD2(hem.lowerBound, max(hem.lowerBound + least, hem.upperBound)), spacing: max(spacing, 0), noise: max(noise, 0), ripple: max(ripple, 0), drift: drift,
                attenuation: max(attenuation, 0), curtains: UInt32(min(max(curtains, 1), Int(shader_most_curtains))), octaves: NoiseOctaves(detail: 2, roughness: 0.52, lacunarity: 2.13),
                rippleRate: 1.27, flow: 0.21, rays: SIMD2(6, 0.88))
            return EffectDraw(function, record)
        case .silk(
            let frequency, let angle, let folds, let speed, let sheen, let highlight, let shadow, let light, let seed, let direction, let radius, let noise, let roughness, let anisotropy, let ambient,
            let limit):
            let record = SilkRecord(
                shadow: color(shadow), light: color(light), scale: max(frequency, least), angle: Float(angle.radians), folds: max(folds, 0), sheen: unit(sheen), highlight: max(highlight, 0),
                phase: turned(speed), seed: seed, lamp: SIMD4(direction.x, direction.y, direction.z, min(max(Float(radius.radians), 0), .pi / 2)), noise: noise, roughness: unit(roughness),
                anisotropy: min(max(anisotropy, -1), 1), ambient: max(ambient, 0), limit: max(limit, 0), warp: SIMD2(1.6, 3.2), drift: SIMD2(0.19, -0.15), contrast: 0.8)
            return EffectDraw(function, record)
        case .threads(let count, let spread, let amplitude, let speed, let width, let center, let intensity, let ground, let lower, let upper, let seed, let sway, let core, let halo, let haloWidth):
            let record = ThreadsRecord(
                ground: color(ground), lower: color(lower), upper: color(upper), spread: max(spread, 0), amplitude: amplitude, width: max(width, least), center: center, intensity: max(intensity, 0),
                phase: turned(speed), strands: UInt32(min(max(count, 1), Int(shader_most_strands))), seed: seed, sway: sway, core: max(core, 0), halo: max(halo, 0), haloWidth: max(haloWidth, least),
                waves: SIMD2(2.6, 3.1), drift: SIMD2(0.33, 0.29), ripple: 7, stagger: 0.73)
            return EffectDraw(function, record)
        case .hexPulse(let cell, let events, let strength, let speed, let decay, let gap, let idle, let ground, let active, let attack):
            let interaction = context.interaction
            let pointer =
                interaction.isActive && strength > 0
                ? [Pulse(origin: SIMD2(Float(interaction.normalizedLocation.x), Float(interaction.normalizedLocation.y)), time: context.time - Double(max(attack, 0)), strength: strength)] : []
            let live = events.filter { $0.window(in: size, cell: cell, speed: speed, decay: decay, attack: attack)?.contains(context.time) == true }
            let waves = (pointer + live).prefix(Int(shader_most_hex_waves)).map { pulse in HexWaveRecord(origin: pulse.origin, elapsed: Float(context.time - pulse.time), strength: max(pulse.strength, 0)) }
            let record = HexPulseRecord(
                ground: color(ground), active: color(active), size: max(cell, 1), speed: max(speed, least), decay: max(decay, least), gap: max(gap, 0), resting: unit(idle), waves: UInt32(waves.count),
                attack: max(attack, 0))
            return EffectDraw(function, record, payload: Data(elements: waves))
        case .truchet(let cell, let width, let phase, let speed, let bands, let ground, let path, let crossings, let gap, let seed, let contrast, let bevel):
            let record = TruchetRecord(
                ground: color(ground), path: color(path), cell: max(cell, 1), width: min(max(width, 0), 0.3), phase: phase - turned(speed), bands: Float(bands), crossings: unit(crossings),
                gap: min(max(gap, 0), 0.25), seed: seed, contrast: min(max(contrast, 0), 0.5), bevel: max(bevel, 0), lip: 0.22)
            return EffectDraw(function, record)
        case .layeredRidges(
            let layers, let roughness, let haze, let frequency, let sun, let drift, let sky, let terrain, let seed, let horizon, let rise, let relief, let parallax, let shade, let crestWidth,
            let crestGain):
            let record = RidgesRecord(
                sky: color(sky), terrain: color(terrain), roughness: unit(roughness), haze: 0.72 * max(haze, 0), frequency: max(frequency, least), sun: max(sun, 0), travel: turned(drift),
                layers: UInt32(min(max(layers, 1), Int(shader_most_ridges))), seed: seed, horizon: horizon, rise: rise, relief: max(relief, 0), parallax: max(parallax, 0), shade: unit(shade),
                crestWidth: max(crestWidth, 0), crestGain: max(crestGain, 0))
            return EffectDraw(function, record)
        }
    }

    public func encode(to output: any MTLTexture, into graph: inout PassGraph, context: EffectContext = .idle) throws(RenderingError) {
        try output.validateField(inputs: [], device: graph.commandQueue.device)
        let record = draw(in: context.size(of: output), context: context, budget: .full).record
        let frame = EffectFrameRecord(context, in: output.pixelFormat, size: record.count)
        try EffectLibrary.encode(
            [EffectLibrary.pass(function.generator, textures: [output], buffers: [.value(frame), .bytes(Array(record), accesses: [])])], into: &graph, label: "Effects.\(function.generator)")
    }

    @MainActor public func view(configuration: MetalSurfaceConfiguration = .init()) -> some View { Color.clear.surfaceEffect(BackdropSurface(effect: self, configuration: configuration)) }
}

private struct BackdropSurface: FiniteSurfaceEffect {
    let effect: BackgroundEffect
    let configuration: MetalSurfaceConfiguration

    var drivers: EffectDriver { effect.drivers }
    var authoredColors: Set<Color> { effect.authoredColors }

    func animationWindows(in size: CGSize, budget: EffectBudget) -> [Range<Double>]? { effect.animationWindows(in: size, budget: budget) }

    func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] {
        [
            .surface(configuration: configuration, cadence: .demand, pipelines: [.compute(effect.function.generator)]) { graph, drawable, _, _, liveContext, _, _ throws(RenderingError) in
                try effect.encode(to: drawable.texture, into: &graph, context: liveContext)
            }
        ]
    }
}
