internal import Appearance
public import CoreGraphics
internal import Motion
internal import ShaderLayout
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum SurfaceFinishEffect: InlineSurfaceEffect {
    public enum FoilVariant: UInt32, Hashable, CaseIterable, Sendable {
        case rainbow = 0
        case etched = 1
        case liquid = 2
        case crackedIce = 3
        case cosmos = 4
        case galaxy = 5
        case sunburst = 6

        var shaderMode: UInt32 { rawValue % 4 }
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

    case foil(variant: FoilVariant = .rainbow, intensity: CGFloat = 0.55, scale: CGFloat = 1.5, phaseShift: CGFloat = 0, tint: Color? = nil)
    case glitter(density: CGFloat = 64, threshold: CGFloat = 0.88, tint: Color? = nil, opacity: CGFloat = 0.85)
    case metallicCoat(
        preset: MetallicPreset? = nil,
        roughness: CGFloat = 0.28,
        metalness: CGFloat = 0.75,
        brushAmount: CGFloat = 0.35,
        tint: Color? = nil,
        specularColor: Color? = nil,
    )
    case specularSweep(angle: Angle = .degrees(35), progress: CGFloat? = nil, width: CGFloat = 0.18, intensity: CGFloat = 0.6, tint: Color? = nil)

    public var requiresClock: Bool {
        switch self {
            case .foil: true
            case .specularSweep(_, let progress, _, _, _): progress == nil
            case .glitter, .metallicCoat: false
        }
    }

    internal func inlinePass(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> InlinePass {
        switch self {
            case .foil(let variant, let intensity, let scale, let phaseShift, let tint):
                let loc = context.interaction.normalizedLocation
                let tilt = context.interaction.isActive ? SIMD2(Float(loc.x - 0.5) * 2.0, Float(loc.y - 0.5) * 2.0) : SIMD2<Float>(0.6, 0.4)
                let uniforms = rasm_effect_uniforms.make(
                    primary: context.resolveColor(tint, fallback: \.primaryInk),
                    params0: SIMD4(tilt.x, tilt.y, Float(max(0.25, scale)), Float(min(max(intensity, 0), 1))),
                    params1: SIMD4(Float(phaseShift), 0, 0, 0),
                    mode: variant.shaderMode,
                    time: Float(context.time),
                )
                return .color(EffectShaderID.iridescentFoil.shader(uniforms))
            case .glitter(let density, let threshold, let tint, let opacity):
                let loc = context.interaction.normalizedLocation
                let tilt = context.interaction.isActive ? SIMD2(Float(loc.x - 0.5) * 1.4, Float(loc.y - 0.5) * 1.4) : SIMD2<Float>(0.2, -0.2)
                let uniforms = rasm_effect_uniforms.make(
                    primary: context.resolveColor(tint, fallback: \.primaryInk, opacity: min(max(opacity, 0), 1)),
                    params0: SIMD4(Float(min(max(density, 8), 256)), Float(min(max(threshold, 0.05), 0.99)), tilt.x, tilt.y),
                )
                return .color(EffectShaderID.microGlitter.shader(uniforms))
            case .metallicCoat(let preset, let roughness, let metalness, let brushAmount, let tint, let specularColor):
                let base = preset?.parameters
                let selectedRoughness = base?.roughness ?? roughness
                let selectedMetalness = base?.metalness ?? metalness
                let resolvedRoughness = min(max(selectedRoughness, 0.02), 1)
                let resolvedMetalness = min(max(selectedMetalness, 0), 1)
                let resolvedBrush = max(0, base?.brushAmount ?? brushAmount)
                let resolvedTint = tint.map(context.resolveRGBA) ?? base?.tint ?? context.theme.secondaryInk
                let resolvedSpecular = specularColor.map(context.resolveRGBA) ?? base?.specular ?? context.theme.primaryInk
                let loc = context.interaction.normalizedLocation
                let uniforms = rasm_effect_uniforms.make(
                    primary: resolvedTint,
                    secondary: resolvedSpecular,
                    params0: SIMD4(Float(resolvedRoughness), Float(resolvedMetalness), Float(resolvedBrush), 0),
                    params1: SIMD4(Float(loc.x), Float(loc.y), 0, 0),
                )
                return .color(EffectShaderID.metallicCoat.shader(uniforms))
            case .specularSweep(let angle, let progress, let width, let intensity, let tint):
                let fallbackProgress = CGFloat((context.time * 0.45).truncatingRemainder(dividingBy: 1.0))
                let resolvedProgress = progress.map { (value: CGFloat) -> CGFloat in min(max(value, 0), 1) } ?? fallbackProgress
                let uniforms = rasm_effect_uniforms.make(
                    primary: context.resolveColor(tint, fallback: \.primaryInk),
                    params0: SIMD4(Float(cos(angle.radians)), Float(sin(angle.radians)), Float(resolvedProgress), Float(max(0.02, width))),
                    params1: SIMD4(Float(max(0, intensity)), 0, 0, 0),
                )
                return .color(EffectShaderID.specularSweep.shader(uniforms))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == SurfaceFinishEffect {
    public static func finish(_ effect: SurfaceFinishEffect) -> SurfaceFinishEffect { effect }
}
