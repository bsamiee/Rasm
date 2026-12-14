internal import Interface
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency internal import QuartzCore
public import Rendering
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum BackgroundEffect: InlineSurfaceEffect, FiniteSurfaceEffect {
    public enum Tiling: UInt8, Equatable, Sendable {
        case square
        case hexagonal
        case triangular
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

    public struct Pulse: Equatable, Sendable {
        public var origin: SIMD2<Float>
        public var time: Double
        public var strength: Float

        public init(origin: SIMD2<Float>, time: Double, strength: Float = 1) {
            self.origin = origin
            self.time = time
            self.strength = strength
        }

        fileprivate func window(in extent: CGSize, cell: Float, speed: Float, decay: Float) -> Range<Double>? {
            let dx = max(abs(Double(origin.x)), abs(1 - Double(origin.x))) * Double(extent.width)
            let dy = max(abs(Double(origin.y)), abs(1 - Double(origin.y))) * Double(extent.height)
            let far = SIMD2(dx, dy) * (1 / Double(max(1, cell)))
            let rings = max(far.x * 2 / 3, far.x / 3 + far.y / 3.0.squareRoot()) + 2
            let flight = rings / Double(max(speed, 0.0001))
            let tail = Double(max(decay, 0.0001)) * log(max(1, Double(strength) * 256))
            let end = time + flight + tail
            return time.isFinite && end.isFinite && end > time && strength.isFinite && strength > 0 && origin.x.isFinite && origin.y.isFinite ? time..<end : nil
        }
    }

    case colorField(points: [ColorPoint], falloff: Float, speed: Float = 0, grain: Float = 1, seed: UInt32 = 0)
    case girih(tiling: Tiling, size: Float, contactAngle: Angle, width: Float, gap: Float, weave: Float, relief: Float, ground: Color, upper: Color, lower: Color)
    case studio(horizon: Float, curve: Float, pool: SIMD2<Float>, radius: Float, contact: Float, wall: Color, floor: Color)
    case aurora(speed: Float, altitude: Float, height: Float, folds: Float, intensity: Float, sky: Color, lower: Color, upper: Color, seed: UInt32 = 0)
    case silk(scale: Float, angle: Angle, folds: Float, speed: Float, sheen: Float, highlight: Float, shadow: Color, light: Color, seed: UInt32 = 0)
    case threads(count: Int, spread: Float, amplitude: Float, speed: Float, width: Float, center: Float, intensity: Float, ground: Color, lower: Color, upper: Color, seed: UInt32 = 0)
    case hexPulse(size: Float, events: [Pulse], pointerStrength: Float = 0, speed: Float, decay: Float, gap: Float, restingGlow: Float = 0, ground: Color, active: Color)
    case truchet(cell: Float, width: Float, phase: Float, speed: Float, bands: UInt8, ground: Color, path: Color, crossings: Float = 0.2, weaveGap: Float = 0.03, seed: UInt32 = 0)
    case layeredRidges(layers: Int, roughness: Float, haze: Float, frequency: Float, sunHeight: Float, drift: Float, sky: Color, terrain: Color, seed: UInt32 = 0)

    public var drivers: EffectDriver {
        switch self {
        case .colorField(let points, _, let speed, _, _) where speed != 0 && points.contains(where: { $0.drift != .zero }): .clock
        case .aurora(let speed, _, _, _, _, _, _, _, _) where speed != 0: .clock
        case .silk(_, _, _, let speed, _, _, _, _, _) where speed != 0: .clock
        case .threads(_, _, _, let speed, _, _, _, _, _, _, _) where speed != 0: .clock
        case .hexPulse(_, let events, let pointer, _, _, _, _, _, _): EffectDriver(events.isEmpty ? [] : [.clock]).union(pointer > 0 ? .hover : [])
        case .truchet(_, _, _, let speed, _, _, _, _, _, _) where speed != 0: .clock
        case .layeredRidges(_, _, _, _, _, let drift, _, _, _) where drift != 0: .clock
        default: []
        }
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .colorField(let points, _, _, _, _): Set(points.prefix(16).map(\.color))
        case .girih(_, _, _, _, _, _, _, let ground, let upper, let lower), .aurora(_, _, _, _, _, let ground, let lower, let upper, _),
            .threads(_, _, _, _, _, _, _, let ground, let lower, let upper, _):
            [ground, upper, lower]
        case .studio(_, _, _, _, _, let first, let second), .silk(_, _, _, _, _, _, let first, let second, _), .hexPulse(_, _, _, _, _, _, _, let first, let second),
            .truchet(_, _, _, _, _, let first, let second, _, _, _), .layeredRidges(_, _, _, _, _, _, let first, let second, _):
            [first, second]
        }
    }

    internal func animationWindows(in size: CGSize, budget _: EffectBudget) -> [Range<Double>]? {
        switch self {
        case .hexPulse(let cell, let events, _, let speed, let decay, _, _, _, _): events.compactMap { $0.window(in: size, cell: cell, speed: speed, decay: decay) }
        default: nil
        }
    }

    private static let backdropFunction = "generate_backdrop"

    fileprivate var pipeline: EffectLibrary.Pipeline { .compute(Self.backdropFunction, constants: parameters(.idle, size: .zero).kindConstants) }

    public func inlinePass(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> InlinePass {
        .color(parameters(context, size: size).shader("generated_backdrop", arguments: VisualShaderParameters.destinationColorArguments))
    }

    public func encode(to output: any MTLTexture, into graph: inout PassGraph, context: EffectContext = .idle) throws(RenderingError) {
        let size = CGSize(width: CGFloat(output.width) * context.pixelLength, height: CGFloat(output.height) * context.pixelLength)
        try render(parameters(context, size: size, encoding: context.destination.textureEncoding(output.pixelFormat)), to: output, into: &graph)
    }

    public func encodeGirihRelief(to output: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
        switch self {
        case .girih: try render(parameters(.idle, size: CGSize(width: output.width, height: output.height), relief: true), to: output, into: &graph)
        default: throw .init(.unmet(.effectCase))
        }
    }

    @MainActor public func view(configuration: MetalSurfaceConfiguration = .init()) -> some View { Color.clear.surfaceEffect(BackdropSurface(effect: self, configuration: configuration)) }

    private func render(_ parameters: VisualShaderParameters, to output: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
        try parameters.encode(Self.backdropFunction, output: output, into: &graph, constants: parameters.kindConstants)
    }

    private func parameters(_ context: EffectContext, size: CGSize, relief: Bool = false, encoding: Float = 0) -> VisualShaderParameters {
        let build = { (kind: UInt8, first: SIMD4<Float>, second: SIMD4<Float>, colors: [Color], seed: UInt32, payload: [SIMD4<Float>]) in
            VisualShaderParameters(
                [.visualControl(kind, seed: seed, time: kind == 6 ? 0 : context.time), first, second, SIMD4(encoding, Float(context.pixelLength), 0, 0)]
                    + (colors.map(context.resolveLinearSRGB) + [.zero, .zero, .zero]).prefix(3) + payload)
        }
        let minimum: Float = 0.0001
        switch self {
        case .colorField(let points, let falloff, let speed, let grain, let seed):
            let visible = points.isEmpty ? [ColorPoint(position: SIMD2(repeating: 0.5), color: .clear)] : Array(points.prefix(16))
            let payload = visible.enumerated().flatMap { index, point in
                let phase = context.time * Double(speed) + Double(index)
                let place = point.position + point.drift * SIMD2(Float(sin(phase)), Float(cos(phase)))
                return [SIMD4(lowHalf: place, highHalf: .zero), context.resolveLinearSRGB(point.color)]
            }
            return build(0, SIMD4(Float(visible.count), min(max(falloff, 0), 64), 0, min(max(grain, 0), 1)), .zero, [], seed, payload)
        case .girih(let tiling, let size, let angle, let width, let gap, let weave, let height, let ground, let upper, let lower):
            return build(
                1, SIMD4(max(size, 1), Float(tiling.rawValue), Float(angle.radians), min(max(width, 0), 0.4)), SIMD4(min(max(gap, 0), 0.4), min(max(weave, 0), 1), relief ? 1 : 0, max(height, 0)),
                [ground, upper, lower], 0, [])
        case .studio(let horizon, let curve, let pool, let radius, let contact, let wall, let floor):
            return build(2, SIMD4(horizon, max(curve, minimum), max(radius, minimum), min(max(contact, 0), 1)), SIMD4(pool.x, pool.y, 0, 0), [wall, floor], 0, [])
        case .aurora(let speed, let altitude, let height, let folds, let intensity, let sky, let lower, let upper, let seed):
            return build(3, SIMD4(speed, max(height, minimum), max(folds, 0), max(intensity, 0)), SIMD4(altitude, 0, 0, 0), [sky, lower, upper], seed, [])
        case .silk(let period, let angle, let folds, let speed, let sheen, let highlight, let shadow, let light, let seed):
            return build(4, SIMD4(max(period, minimum), Float(angle.radians), max(folds, 0), speed), SIMD4(min(max(sheen, 0), 1), max(highlight, 0), 0, 0), [shadow, light], seed, [])
        case .threads(let count, let spread, let amplitude, let speed, let width, let center, let intensity, let ground, let lower, let upper, let seed):
            return build(5, SIMD4(Float(min(max(count, 1), 64)), max(spread, 0), amplitude, speed), SIMD4(max(width, minimum), center, max(intensity, 0), 0), [ground, lower, upper], seed, [])
        case .hexPulse(let cell, let events, let strength, let speed, let decay, let gap, let idle, let ground, let active):
            let interaction = context.interaction
            let pointer =
                interaction.isActive && strength > 0
                ? [Pulse(origin: SIMD2(Float(interaction.normalizedLocation.x), Float(interaction.normalizedLocation.y)), time: context.time, strength: strength)] : []
            let liveEvents = events.filter { $0.window(in: size, cell: cell, speed: speed, decay: decay)?.contains(context.time) == true }.sorted { first, second in first.time > second.time }
            let payload = (pointer + liveEvents).prefix(32).map { SIMD4($0.origin.x, $0.origin.y, Float($0.time - context.time), max($0.strength, 0)) }
            return build(6, SIMD4(max(cell, 1), max(speed, minimum), max(decay, minimum), max(gap, 0)), SIMD4(Float(payload.count), min(max(idle, 0), 1), 0, 0), [ground, active], 0, payload)
        case .truchet(let cell, let width, let phase, let speed, let bands, let ground, let path, let crossings, let gap, let seed):
            return build(7, SIMD4(max(cell, 1), min(max(width, 0), 0.3), phase, speed), SIMD4(Float(bands), min(max(crossings, 0), 1), min(max(gap, 0), 0.25), 0), [ground, path], seed, [])
        case .layeredRidges(let layers, let roughness, let haze, let frequency, let sun, let drift, let sky, let terrain, let seed):
            return build(8, SIMD4(Float(min(max(layers, 1), 16)), min(max(roughness, 0), 1), max(haze, 0), drift), SIMD4(max(frequency, minimum), max(sun, 0), 0, 0), [sky, terrain], seed, [])
        }
    }
}

private struct BackdropSurface: FiniteSurfaceEffect {
    let effect: BackgroundEffect
    let configuration: MetalSurfaceConfiguration

    var drivers: EffectDriver { effect.drivers }
    var authoredColors: Set<Color> { effect.authoredColors }

    func animationWindows(in size: CGSize, budget: EffectBudget) -> [Range<Double>]? { effect.animationWindows(in: size, budget: budget) }

    func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] {
        [
            .surface(configuration: configuration, cadence: .demand, pipelines: [effect.pipeline]) { graph, drawable, _, _, liveContext, _, _ throws(RenderingError) in
                try effect.encode(to: drawable.texture, into: &graph, context: liveContext)
            }
        ]
    }
}
