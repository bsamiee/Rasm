public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Interface
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal struct FinishFunction: EffectFunction {
    enum Finish: Hashable {
        case foil(SurfaceFinishEffect.FoilVariant)
        case glitter
        case coat
        case sweep
        case glare

        static let allCases = SurfaceFinishEffect.FoilVariant.allCases.map(Self.foil) + [.glitter, .coat, .sweep, .glare]

        fileprivate var name: String {
            switch self {
            case .foil(.rainbow): "foil_rainbow"
            case .foil(.etched): "foil_etched"
            case .foil(.liquid): "foil_liquid"
            case .foil(.crackedIce): "foil_cracked"
            case .foil(.cosmos): "foil_cosmos"
            case .foil(.galaxy): "foil_galaxy"
            case .foil(.sunburst): "foil_sunburst"
            case .glitter: "glitter"
            case .coat: "metallic_coat"
            case .sweep: "specular_sweep"
            case .glare: "point_glare"
            }
        }
    }

    static let allCases = Finish.allCases.flatMap { finish in [Self(finish: finish, masked: false), Self(finish: finish, masked: true)] }

    let finish: Finish
    let masked: Bool

    var name: String { masked ? "masked_\(finish.name)" : finish.name }
    var kernel: String { "image_\(finish.name)" }
    var usage: Shader.UsageType { .colorEffect }
    var readsImage: Bool { masked }
    var kernelReadsImage: Bool { true }
    var dithersColor: Bool {
        switch finish {
        case .foil, .coat: true
        case .glitter, .sweep, .glare: false
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum SurfaceFinishEffect: DrawnEffect {
    // --- [INPUTS]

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

    public enum FoilVariant: UInt32, Hashable, CaseIterable, Sendable {
        case rainbow = 0
        case etched = 1
        case liquid = 2
        case crackedIce = 3
        case cosmos = 4
        case galaxy = 5
        case sunburst = 6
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

    // --- [PATTERNS]

    case foil(
        variant: FoilVariant = .rainbow, intensity: CGFloat = 0.55, scale: CGFloat = 1.5, phaseShift: CGFloat = 0, tint: Color? = nil,
        orientation: Position = .pointer(resting: UnitPoint(x: 0.8, y: 0.7)), phaseCyclesPerSecond: Double = 0.15, patternDepth: Float = 1, seed: UInt32 = 0)
    case glitter(
        density: CGFloat = 64, threshold: CGFloat = 0.88, tint: Color? = nil, opacity: CGFloat = 0.85, orientation: Position = .pointer(resting: UnitPoint(x: 0.5 + 0.2 / 1.4, y: 0.5 - 0.2 / 1.4)),
        seed: UInt32 = 0)
    case metallicCoat(
        preset: MetallicPreset? = nil, roughness: CGFloat = 0.28, metalness: CGFloat = 0.75, brushAmount: CGFloat = 0.35, tint: Color? = nil, specularColor: Color? = nil,
        highlight: Position = .pointer())
    case specularSweep(angle: Angle = .degrees(35), progress: CGFloat? = nil, width: CGFloat = 0.18, intensity: CGFloat = 0.6, tint: Color? = nil)
    case pointGlare(radius: CGFloat, position: Position = .pointer(), intensity: CGFloat = 0.6, tint: Color? = nil)

    // --- [ROUTES]

    public var drivers: EffectDriver {
        switch self {
        case .foil(_, let intensity, _, _, _, let orientation, let rate, _, _) where intensity > 0: orientation.drivers.union(rate.isFinite && rate != 0 ? .clock : [])
        case .foil: []
        case .specularSweep(_, let progress, _, _, _): progress == nil ? .clock : []
        case .glitter(_, _, _, _, let orientation, _), .metallicCoat(_, _, _, _, _, _, let orientation), .pointGlare(_, let orientation, _, _): orientation.drivers
        }
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .foil(_, _, _, _, let tint, _, _, _, _), .glitter(_, _, let tint, _, _, _), .specularSweep(_, _, _, _, let tint), .pointGlare(_, _, _, let tint): Set([tint].compactMap(\.self))
        case .metallicCoat(_, _, _, _, let tint, let specular, _): Set([tint, specular].compactMap(\.self))
        }
    }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw { draw(context, coverage: CoverageField()) }

    public func masked(by coverage: CoverageField) -> MaskedFinish { MaskedFinish(finish: self, coverage: coverage) }

    public struct MaskedFinish: DrawnEffect {
        fileprivate let finish: SurfaceFinishEffect
        fileprivate let coverage: CoverageField

        public var authoredColors: Set<Color> { finish.authoredColors }
        public var drivers: EffectDriver { finish.drivers }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw { finish.draw(context, coverage: coverage) }
    }

    private func draw(_ context: EffectContext, coverage field: CoverageField) -> EffectDraw {
        let coverage = field.record
        let ink: (Color?) -> SIMD4<Float> = { tint in context.resolveColor(tint, fallback: \.primaryInk) }
        let drawn = { (finish: FinishFunction.Finish, record: any BitwiseCopyable, colors: [SIMD4<Float>]) in
            EffectDraw(FinishFunction(finish: finish, masked: field.image != nil), record, colors: colors, image: field.image)
        }
        switch self {
        case .foil(let variant, let intensity, let scale, let phaseShift, let tint, let orientation, let rate, let depth, let seed):
            return drawn(
                .foil(variant),
                FoilRecord(
                    coverage: coverage, tilt: orientation.resolve(context) * 2 - 1, scale: Float(max(0.25, scale)), intensity: Float(min(max(intensity, 0), 1)), shift: Self.turn(Double(phaseShift)),
                    turn: Self.turn(rate * context.time), depth: depth.isFinite ? depth : 0, seed: seed), [ink(tint)])
        case .glitter(let density, let threshold, let tint, let opacity, let orientation, let seed):
            return drawn(
                .glitter,
                GlitterRecord(
                    coverage: coverage, tilt: (orientation.resolve(context) - 0.5) * 1.4, density: Float(min(max(density, 8), 256)), threshold: Float(min(max(threshold, 0.05), 0.99)), seed: seed),
                [context.resolveColor(tint, fallback: \.primaryInk, opacity: min(max(opacity, 0), 1))])
        case .metallicCoat(let preset, let roughness, let metalness, let brushAmount, let tint, let specularColor, let highlight):
            let base = preset?.parameters
            return drawn(
                .coat,
                CoatRecord(
                    coverage: coverage, highlight: highlight.resolve(context), roughness: Float(min(max(base?.roughness ?? roughness, 0.02), 1)),
                    metalness: Float(min(max(base?.metalness ?? metalness, 0), 1)), brush: Float(max(0, base?.brushAmount ?? brushAmount))),
                [tint.map(context.resolveRGBA) ?? base?.tint ?? context.theme.secondaryInk, specularColor.map(context.resolveRGBA) ?? base?.specular ?? context.theme.primaryInk])
        case .specularSweep(let angle, let progress, let width, let intensity, let tint):
            let travelled = progress.map { value in min(max(value, 0), 1) } ?? CGFloat((context.time * 0.45).truncatingRemainder(dividingBy: 1))
            return drawn(
                .sweep,
                SweepRecord(
                    coverage: coverage, axis: SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), progress: Float(travelled), width: Float(max(0.02, width)),
                    intensity: Float(max(0, intensity))), [ink(tint)])
        case .pointGlare(let radius, let position, let intensity, let tint):
            return drawn(
                .glare,
                GlareRecord(
                    coverage: coverage, center: position.resolve(context), radius: radius.isFinite ? Float(max(radius, 0)) : 0, intensity: intensity.isFinite ? Float(min(max(intensity, 0), 1)) : 0),
                [ink(tint)])
        }
    }

    private static func turn(_ value: Double) -> Float { value.isFinite ? Float(value.truncatingRemainder(dividingBy: 1)) : 0 }
}
