public import CoreGraphics
public import EffectsLayout
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum FinishFunction: String, EffectFunction {
    case foil
    case glitter
    case coat = "metallic_coat"
    case sweep = "specular_sweep"

    var usage: Shader.UsageType {
        switch self {
        case .foil, .glitter: .layerEffect
        case .coat, .sweep: .colorEffect
        }
    }

    var dithersColor: Bool {
        switch self {
        case .foil, .coat: true
        case .glitter, .sweep: false
        }
    }
}

public enum SurfaceFinishEffect: Sendable {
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
            let point =
                switch self {
                case .fixed(let point): point
                case .pointer(let resting): context.interaction.location(resting: resting)
                case .drag(let resting): context.interaction.location(resting: resting, whilePressed: true)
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

    // --- [EFFECTS]

    @MemberwiseInit(.public) public struct Foil: DrawnEffect {
        public var relief: shader_foil_relief = .flat
        public var grating: metal_grating? = nil
        public var intensity: CGFloat = 0.35
        public var scale: CGFloat = 1.5
        public var phaseShift: CGFloat = 0
        public var tint: Color? = nil
        public var orientation: Position = .pointer(resting: UnitPoint(x: 0.8, y: 0.7))
        public var phaseCyclesPerSecond: Double = 0.15
        public var patternDepth: Float = 1
        public var seed: UInt32 = 0
        public var hueRange: ClosedRange<Float> = 0...1
        public var crossing: Float = 0
        public var rocking: Float = 0.15
        public var roughness: Float = 0.24
        public var light: MaterialLighting.Light = .key
        public var stars: Scatter? = nil
        public var starSoftness: Float = 0.35

        public var drivers: EffectDriver {
            let turning: EffectDriver = phaseCyclesPerSecond.isFinite && phaseCyclesPerSecond != 0 ? .clock : []
            return intensity > 0 ? orientation.drivers.union(turning).union(stars?.drivers ?? []) : []
        }
        public var authoredColors: Set<Color> { .stated(tint, light.color) }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let scatter = stars?.record(at: frame.context.time) ?? shader_scatter()
            let record = EffectsLayout.shader_foil(
                stars: scatter, light: light.bearing(), center: orientation.resolve(frame.context), hue: SIMD2(hueRange.lowerBound, hueRange.upperBound - hueRange.lowerBound),
                relief: relief.scaled(Float(max(0.25, scale)) / 1.5, depth: patternDepth.isFinite ? patternDepth : 0),
                grating: grating ?? metal_grating(period: Float(min(max(scale, 0.3), 1000)), depth: 0.14, duty: 0.5), intensity: Float(min(max(intensity, 0), 1)),
                phase: turn(Double(phaseShift) + phaseCyclesPerSecond * frame.context.time), roughness: min(max(roughness, 0.02), 1), softness: min(max(starSoftness, 0), 1),
                rocking: rocking.isFinite ? rocking : 0, crossing: min(max(crossing, 0), 1), seed: seed)
            return EffectDraw(
                FinishFunction.foil, record, colors: [light.beam(tint, in: frame.context)], images: stars?.pictures(in: frame.bounds.size) ?? [], reach: scatter.reach(in: frame.bounds.size))
        }
    }

    @MemberwiseInit(.public) public struct Glitter: DrawnEffect {
        public var flakes: Scatter = .flakes
        public var tint: Color? = nil
        public var opacity: CGFloat = 0.85
        public var orientation: Position = .pointer()
        public var tilt: Angle = .degrees(65)
        public var roughness: Float = 0.13
        public var light: MaterialLighting.Light = .key
        public var edgeSoftness: Float = 0.35
        public var spikeGain: Float = 0.55
        public var spikeReach: Float = 2.2
        public var spikeAngle: Angle = .zero

        public var drivers: EffectDriver { orientation.drivers.union(flakes.drivers) }
        public var authoredColors: Set<Color> { .stated(tint, light.color) }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let scatter = flakes.record(at: frame.context.time)
            let record = EffectsLayout.shader_glitter(
                flakes: scatter, light: light.bearing(offset: (orientation.resolve(frame.context) - 0.5) * 1.4), tilt: min(max(0, Float(tilt.radians)), .pi / 2),
                roughness: min(max(roughness, 0.02), 1), opacity: Float(min(max(opacity, 0), 1)), softness: min(max(edgeSoftness, 0), 1), spike_gain: max(spikeGain, 0),
                spike_reach: max(spikeReach, 0), spike_angle: Float(spikeAngle.radians))
            return EffectDraw(
                FinishFunction.glitter, record, colors: [light.beam(tint, in: frame.context)], images: flakes.pictures(in: frame.bounds.size), reach: scatter.reach(in: frame.bounds.size))
        }
    }

    @MemberwiseInit(.public) public struct MetallicCoat: DrawnEffect {
        public var roughness: CGFloat = 0.28
        public var metalness: CGFloat = 0.75
        public var brushAmount: CGFloat = 0.35
        public var tint: Color = .white
        public var specularColor: Color = .white
        public var highlight: Position = .pointer()
        public var brushFrequency: SIMD2<Float> = SIMD2(180, 12)
        public var brushAngle: Angle = .zero
        public var highlightStrength: Float = 0.45
        public var light: MaterialLighting.Light = .key
        public var dome: Float = 0.55
        public var relief: Float = 0.28
        public var seed: UInt32 = 0

        public init(_ preset: MetallicPreset) {
            let look = preset.parameters
            self.init(
                roughness: look.roughness, metalness: look.metalness, brushAmount: look.brushAmount, tint: EffectContext.color(inLinearDisplayP3: look.tint),
                specularColor: EffectContext.color(inLinearDisplayP3: look.specular))
        }

        public var drivers: EffectDriver { highlight.drivers }
        public var authoredColors: Set<Color> { [tint, specularColor, light.color] }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let lamp = MaterialLighting.Light(
                direction: light.direction, intensity: 1, color: EffectContext.color(inLinearDisplayP3: light.beam(specularColor, in: frame.context)), angularRadius: light.angularRadius)
            let room = MaterialLighting(roughness: Float(roughness), environment: 1, lights: [lamp]).illumination(in: frame.context)
            let record = shader_coat(
                room: room.record, center: highlight.resolve(frame.context), pitch: pointwiseMax(.zero, brushFrequency), angle: Float(brushAngle.radians),
                roughness: Float(min(max(roughness, 0.02), 1)), metalness: Float(min(max(metalness, 0), 1)), brush: Float(min(max(brushAmount, 0), 0.99)), intensity: max(0, highlightStrength),
                dome: max(0, dome), relief: max(0, relief), seed: seed)
            return EffectDraw(FinishFunction.coat, record, payload: room.lamps, colors: [frame.context.resolveRGBA(tint)])
        }
    }

    @MemberwiseInit(.public) public struct SpecularSweep: DrawnEffect {
        public var angle: Angle = .degrees(35)
        public var progress: CGFloat? = nil
        public var width: CGFloat = 0.18
        public var intensity: CGFloat = 0.6
        public var tint: Color? = nil
        public var sweepsPerSecond: Double = 0.45
        public var pause: Double = 0

        public var drivers: EffectDriver { progress == nil && sweepsPerSecond.isFinite && sweepsPerSecond != 0 ? .clock : [] }
        public var authoredColors: Set<Color> { .stated(tint) }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let duty = 1 / (1 + abs(sweepsPerSecond) * max(0, pause))
            let phase = sweepsPerSecond.isFinite && duty > 0 ? min(1, Double(turn(frame.context.time * abs(sweepsPerSecond) * duty)) / duty) : 0
            let travelled = progress.map { value in min(max(value, 0), 1) } ?? CGFloat(sweepsPerSecond >= 0 ? phase : 1 - phase)
            let record = EffectsLayout.shader_sweep(
                axis: SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), progress: Float(travelled), width: Float(max(0.02, width)), intensity: Float(max(0, intensity)))
            return EffectDraw(FinishFunction.sweep, record, colors: [frame.context.resolveRGBA(tint ?? .white)])
        }
    }

    @MemberwiseInit(.public) public struct PointGlare: DrawnEffect {
        public var radius: CGFloat = 120
        public var position: Position = .pointer()
        public var intensity: CGFloat = 0.6
        public var arms: Int = 6
        public var sharpness: Float = 18
        public var core: Float = 1 / 6
        public var star: Float = 0.6
        public var tint: Color? = nil

        public var drivers: EffectDriver { position.drivers }
        public var authoredColors: Set<Color> { .stated(tint) }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let side = Float(max(1, frame.bounds.size.shortSide))
            let color = frame.context.resolveLinearSRGB(tint ?? .white)
            let place = position.resolve(frame.context)
            let size = (radius.isFinite ? Float(max(radius, 0)) : 0) / side
            let middle = max(core, 0.001) * size
            var spikes = imaging_flare_element(.star, light: SIMD3(repeating: max(star, 0)), size: size)
            (spikes.spikes, spikes.sharpness, spikes.falloff) = (UInt32(max(arms, 0)), max(sharpness, 0), 2)
            let lamp = imaging_lamp(
                at: UnitPoint(x: CGFloat(place.x), y: CGFloat(place.y)), in: frame.bounds.size,
                light: SIMD3(color.x, color.y, color.z) * color.w * (intensity.isFinite ? Float(max(intensity, 0)) : 0), radius: 0.25 * middle)
            return EffectDraw(lamp: lamp, through: Lens_pupil(), elements: [imaging_flare_element(.glow, light: .one, size: middle)] + (arms > 0 ? [spikes] : []))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func turn(_ value: Double) -> Float { value.isFinite ? Float(value - floor(value)) : 0 }

extension shader_scatter {
    fileprivate func reach(in size: CGSize) -> CGSize {
        let side = Float(min(size.width, size.height))
        return .square(min(Float(max(size.width, size.height)), side * elements.spacing * exp2(Float(elements.levels))))
    }
}

extension MaterialLighting.Light {
    fileprivate func beam(_ tint: Color?, in context: EffectContext) -> SIMD4<Float> {
        let resolved = context.resolveRGBA(color) * context.resolveRGBA(tint ?? .white)
        return SIMD4(SIMD3(resolved.x, resolved.y, resolved.z) * (max(0, intensity) * resolved.w), 1)
    }
}

extension shader_foil_relief {
    public static let flat = shader_foil_relief_flat
    public static let etched = shader_foil_relief_etched
    public static let liquid = shader_foil_relief_liquid
    public static let crackedIce = shader_foil_relief_cracked_ice
    public static let spiral = shader_foil_relief_spiral
    public static let rings = shader_foil_relief_rings
    public static let lattice = shader_foil_relief_lattice
    public static let sunburst = shader_foil_relief_sunburst

    fileprivate func scaled(_ scale: Float, depth: Float) -> Self {
        var relief = self
        (relief.lines, relief.cross_lines, relief.winding, relief.circles) = (lines * scale, cross_lines * scale, winding * scale, circles * scale)
        (relief.grain, relief.tiles) = (grain * scale, tiles * scale)
        (relief.waves, relief.crossed, relief.clouds, relief.facets, relief.tiled) = (waves * depth, crossed * depth, clouds * depth, facets * depth, tiled * depth)
        return relief
    }
}

extension shader_foil_relief { public static func == (left: Self, right: Self) -> Bool { identical(left, right) } }
extension metal_grating { public static func == (left: Self, right: Self) -> Bool { identical(left, right) } }

extension Scatter {
    public static let foilStars = Self(spacing: 0.025, size: 0.0012, density: 0.22, brightness: -2, levels: 3, rise: 0.65)
    public static let flakes = Self(spacing: 0.012, size: 0.0012, density: 0.32, brightness: -1, evenness: 0.3, levels: 3, growth: 0.3, rise: 0.55)
}

extension SurfaceEffect where Self == SurfaceFinishEffect.Foil { public static var foil: Self { Self() } }
extension SurfaceEffect where Self == SurfaceFinishEffect.Glitter { public static var glitter: Self { Self() } }
extension SurfaceEffect where Self == SurfaceFinishEffect.MetallicCoat {
    public static var metallicCoat: Self { Self() }
    public static func metallicCoat(_ preset: SurfaceFinishEffect.MetallicPreset) -> Self { Self(preset) }
}
extension SurfaceEffect where Self == SurfaceFinishEffect.SpecularSweep { public static var specularSweep: Self { Self() } }
extension SurfaceEffect where Self == SurfaceFinishEffect.PointGlare { public static var pointGlare: Self { Self() } }
