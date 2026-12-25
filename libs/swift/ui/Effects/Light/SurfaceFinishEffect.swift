public import CoreGraphics
public import EffectsLayout
internal import Interface
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum FinishFunction: String, EffectFunction {
    case foil
    case glitter
    case coat = "metallic_coat"
    case sweep = "specular_sweep"
    case glare = "point_glare"

    var usage: Shader.UsageType {
        switch self {
        case .foil, .glitter: .layerEffect
        case .coat, .sweep, .glare: .colorEffect
        }
    }

    var dithersColor: Bool {
        switch self {
        case .foil, .coat: true
        case .glitter, .sweep, .glare: false
        }
    }
}

public enum SurfaceFinishEffect: DrawnEffect {
    public enum Position: Equatable, Sendable {
        case fixed(UnitPoint)
        case pointer(resting: UnitPoint = .center)
        case drag(resting: UnitPoint = .center)

        fileprivate var drivers: EffectDriver {
            switch self {
            case .fixed: []
            case .pointer: .hover
            case .drag: .drag
            }
        }

        fileprivate func resolve(_ context: EffectContext) -> SIMD2<Float> {
            let interaction = context.interaction
            let point: UnitPoint =
                switch self {
                case .pointer where interaction.isActive, .drag where interaction.phase == .dragging: UnitPoint(x: interaction.normalizedLocation.x, y: interaction.normalizedLocation.y)
                case .fixed(let point), .pointer(let point), .drag(let point): point
                }
            return SIMD2(Float(point.x.isFinite ? min(max(point.x, 0), 1) : 0.5), Float(point.y.isFinite ? min(max(point.y, 0), 1) : 0.5))
        }
    }

    public enum MetallicPreset: Hashable, CaseIterable, Sendable {
        case chrome
        case brushedAluminum
        case titanium
        case gold
        case roseGold
        case copper
        case bronze
        case gunmetal
        case anodizedBlue
        case satinSteel
        case obsidian

        public var parameters: (roughness: CGFloat, metalness: CGFloat, brushAmount: CGFloat, tint: SIMD4<Float>, specular: SIMD4<Float>) {
            switch self {
            case .chrome: (0.08, 0.98, 0.05, SIMD4(0.86, 0.88, 0.90, 1), SIMD4(1, 1, 1, 1))
            case .brushedAluminum: (0.28, 0.88, 0.65, SIMD4(0.78, 0.80, 0.83, 1), SIMD4(0.95, 0.97, 1, 1))
            case .titanium: (0.34, 0.82, 0.45, SIMD4(0.56, 0.55, 0.53, 1), SIMD4(0.88, 0.87, 0.85, 1))
            case .gold: (0.20, 0.95, 0.20, SIMD4(0.92, 0.72, 0.24, 1), SIMD4(1.0, 0.92, 0.65, 1))
            case .roseGold: (0.22, 0.92, 0.22, SIMD4(0.86, 0.58, 0.52, 1), SIMD4(1.0, 0.84, 0.78, 1))
            case .copper: (0.26, 0.90, 0.35, SIMD4(0.84, 0.46, 0.28, 1), SIMD4(1.0, 0.76, 0.58, 1))
            case .bronze: (0.36, 0.82, 0.40, SIMD4(0.60, 0.44, 0.24, 1), SIMD4(0.86, 0.72, 0.48, 1))
            case .gunmetal: (0.38, 0.78, 0.30, SIMD4(0.24, 0.26, 0.30, 1), SIMD4(0.62, 0.66, 0.72, 1))
            case .anodizedBlue: (0.30, 0.84, 0.42, SIMD4(0.20, 0.46, 0.78, 1), SIMD4(0.62, 0.82, 1.0, 1))
            case .satinSteel: (0.32, 0.85, 0.50, SIMD4(0.66, 0.69, 0.73, 1), SIMD4(0.92, 0.94, 0.96, 1))
            case .obsidian: (0.14, 0.62, 0.08, SIMD4(0.10, 0.11, 0.14, 1), SIMD4(0.70, 0.74, 0.82, 1))
            }
        }
    }

    case foil(
        variant: FoilPattern = .rainbow, intensity: CGFloat = 0.35, scale: CGFloat = 1.5, phaseShift: CGFloat = 0, tint: Color? = nil,
        orientation: Position = .pointer(resting: UnitPoint(x: 0.8, y: 0.7)), phaseCyclesPerSecond: Double = 0.15, patternDepth: Float = 1, seed: UInt32 = 0, hueRange: ClosedRange<Float> = 0...1,
        roughness: Float = 0.24, light: MaterialLighting.Light = .key, stars: Scatter = .init(spacing: 0.025, size: 0.0012, density: 0.22, brightness: -2, levels: 3, rise: 0.65),
        starSoftness: Float = 0.35)
    case glitter(
        flakes: Scatter = .init(spacing: 0.012, size: 0.0012, density: 0.32, brightness: -1, evenness: 0.3, levels: 3, growth: 0.3, rise: 0.55), tint: Color? = nil, opacity: CGFloat = 0.85,
        orientation: Position = .pointer(), tilt: Angle = .degrees(65), roughness: Float = 0.13, light: MaterialLighting.Light = .key, edgeSoftness: Float = 0.35, spikeGain: Float = 0.55,
        spikeReach: Float = 2.2, spikeAngle: Angle = .zero)
    case metallicCoat(
        preset: MetallicPreset? = nil, roughness: CGFloat? = nil, metalness: CGFloat? = nil, brushAmount: CGFloat? = nil, tint: Color? = nil, specularColor: Color? = nil,
        highlight: Position = .pointer(), brushFrequency: SIMD2<Float> = SIMD2(180, 12), brushAngle: Angle = .zero, highlightStrength: Float = 0.45, light: MaterialLighting.Light = .key,
        seed: UInt32 = 0)
    case specularSweep(angle: Angle = .degrees(35), progress: CGFloat? = nil, width: CGFloat = 0.18, intensity: CGFloat = 0.6, tint: Color? = nil, sweepsPerSecond: Double = 0.45, pause: Double = 0)
    case pointGlare(radius: CGFloat, position: Position = .pointer(), intensity: CGFloat = 0.6, tint: Color? = nil)

    public var drivers: EffectDriver {
        switch self {
        case .foil(let pattern, let intensity, _, _, _, let orientation, let rate, _, _, _, _, _, let stars, _) where intensity > 0:
            orientation.drivers.union(rate.isFinite && rate != 0 ? .clock : []).union(pattern.hasStars ? stars.drivers : [])
        case .foil: []
        case .specularSweep(_, let progress, _, _, _, let rate, _): progress == nil && rate.isFinite && rate != 0 ? .clock : []
        case .glitter(let flakes, _, _, let orientation, _, _, _, _, _, _, _): orientation.drivers.union(flakes.drivers)
        case .metallicCoat(_, _, _, _, _, _, let orientation, _, _, _, _, _), .pointGlare(_, let orientation, _, _): orientation.drivers
        }
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .foil(_, _, _, _, let tint, _, _, _, _, _, _, let light, _, _), .glitter(_, let tint, _, _, _, _, let light, _, _, _, _): Set([tint, light.color].compactMap(\.self))
        case .specularSweep(_, _, _, _, let tint, _, _), .pointGlare(_, _, _, let tint): Set([tint].compactMap(\.self))
        case .metallicCoat(_, _, _, _, let tint, let specular, _, _, _, _, let light, _): Set([tint, specular, light.color].compactMap(\.self))
        }
    }

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let ink: (Color?) -> SIMD4<Float> = { tint in tint.map(context.resolveRGBA) ?? SIMD4(repeating: 1) }
        func beam(_ light: MaterialLighting.Light, _ color: SIMD4<Float>) -> SIMD4<Float> {
            let resolved = context.resolveRGBA(light.color) * color
            return SIMD4(SIMD3(resolved.x, resolved.y, resolved.z) * (max(0, light.intensity) * resolved.w), 1)
        }
        func samples(_ scatter: ScatterRecord) -> CGSize {
            let side = min(size.width, size.height)
            let reach = min(max(size.width, size.height), side * CGFloat(Double(scatter.elements.spacing) * exp2(Double(scatter.elements.levels))))
            return CGSize(width: reach, height: reach)
        }
        switch self {
        case .foil(let variant, let intensity, let scale, let shift, let tint, let orientation, let rate, let depth, let seed, let hue, let roughness, let light, let stars, let softness):
            let active = variant.hasStars ? stars : nil
            let scatter = active?.record(at: context.time) ?? ScatterRecord()
            let record = FoilRecord(
                stars: scatter, light: light.bearing(), center: orientation.resolve(context), hue: SIMD2(hue.lowerBound, hue.upperBound - hue.lowerBound), scale: Float(max(0.25, scale)),
                intensity: Float(min(max(intensity, 0), 1)), phase: Self.turn(Double(shift) + rate * context.time), depth: depth.isFinite ? depth : 0, roughness: min(max(roughness, 0.02), 1),
                seed: seed, pattern: variant, softness: min(max(softness, 0), 1), grating: Grating(period: Float(min(max(scale, 0.3), 1000)), depth: 0.14, duty: 0.5), motif: variant.motif, rocking: 0.15)
            return EffectDraw(FinishFunction.foil, record, colors: [beam(light, ink(tint))], images: active?.pictures ?? [], reach: samples(scatter))
        case .glitter(let flakes, let tint, let opacity, let orientation, let tilt, let roughness, let light, let softness, let spikeGain, let spikeReach, let spikeAngle):
            let scatter = flakes.record(at: context.time)
            let record = GlitterRecord(
                flakes: scatter, light: light.bearing(offset: (orientation.resolve(context) - 0.5) * 1.4), tilt: min(max(0, Float(tilt.radians)), .pi / 2), roughness: min(max(roughness, 0.02), 1),
                opacity: Float(min(max(opacity, 0), 1)), softness: min(max(softness, 0), 1), spikeGain: max(spikeGain, 0), spikeReach: max(spikeReach, 0), spikeAngle: Float(spikeAngle.radians))
            return EffectDraw(FinishFunction.glitter, record, colors: [beam(light, ink(tint))], images: flakes.pictures, reach: samples(scatter))
        case .metallicCoat(let preset, let roughness, let metalness, let brush, let tint, let specular, let highlight, let frequency, let angle, let strength, let light, let seed):
            let base = preset?.parameters
            let roughness = Float(min(max(roughness ?? base?.roughness ?? 0.28, 0.02), 1))
            let tinted = beam(light, specular.map(context.resolveRGBA) ?? base?.specular ?? SIMD4(repeating: 1))
            let lamp = MaterialLighting.Light(direction: light.direction, intensity: 1, color: EffectContext.color(inLinearDisplayP3: tinted), angularRadius: light.angularRadius)
            let room = MaterialLighting(roughness: roughness, environment: 1, lights: [lamp]).illumination(in: context)
            let record = CoatRecord(
                room: room.record, center: highlight.resolve(context), pitch: pointwiseMax(.zero, frequency), angle: Float(angle.radians), roughness: roughness,
                metalness: Float(min(max(metalness ?? base?.metalness ?? 0.75, 0), 1)), brush: Float(min(max(brush ?? base?.brushAmount ?? 0.35, 0), 0.99)), intensity: max(0, strength), dome: 0.55,
                relief: 0.28, seed: seed)
            return EffectDraw(FinishFunction.coat, record, payload: room.lamps, colors: [tint.map(context.resolveRGBA) ?? base?.tint ?? SIMD4(repeating: 1)])
        case .specularSweep(let angle, let progress, let width, let intensity, let tint, let rate, let pause):
            let duty = 1 / (1 + abs(rate) * max(0, pause))
            let phase = rate.isFinite && duty > 0 ? min(1, Double(Self.turn(context.time * abs(rate) * duty)) / duty) : 0
            let travelled = progress.map { value in min(max(value, 0), 1) } ?? CGFloat(rate >= 0 ? phase : 1 - phase)
            let record = SweepRecord(axis: SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), progress: Float(travelled), width: Float(max(0.02, width)), intensity: Float(max(0, intensity)))
            return EffectDraw(FinishFunction.sweep, record, colors: [ink(tint)])
        case .pointGlare(let radius, let position, let intensity, let tint):
            let record = GlareRecord(center: position.resolve(context), radius: radius.isFinite ? Float(max(radius, 0)) : 0, intensity: intensity.isFinite ? Float(max(intensity, 0)) : 0, arms: 6, sharpness: 18,
                core: 1 / 6, star: 0.6)
            return EffectDraw(FinishFunction.glare, record, colors: [ink(tint)])
        }
    }

    private static func turn(_ value: Double) -> Float { value.isFinite ? Float(value - floor(value)) : 0 }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FoilPattern {
    public static let allCases: [Self] = [.rainbow, .etched, .liquid, .crackedIce, .cosmos, .galaxy, .sunburst]

    fileprivate var hasStars: Bool { self == .cosmos || self == .galaxy }

    fileprivate var motif: SIMD4<Float> {
        switch self {
        case .rainbow, .cosmos: .zero
        case .etched: SIMD4(24, 0, 0, 0.25)
        case .liquid: SIMD4(6, 0, 0, 0.35)
        case .crackedIce: SIMD4(5, 0, 0, 1)
        case .galaxy: SIMD4(2, 3, 0.015, 0.3)
        case .sunburst: SIMD4(0, 24, 0.1, 0.44)
        }
    }
}
