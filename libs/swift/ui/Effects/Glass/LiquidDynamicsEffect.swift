public import CoreGraphics
internal import EffectsLayout
internal import Imaging
internal import Interface
internal import MemberwiseInit
internal import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum LiquidFunction: String, EffectFunction {
    case droplets = "glass_drops"

    var usage: Shader.UsageType { .layerEffect }
}

public enum LiquidDynamicsEffect: Sendable {
    @MemberwiseInit(.public) public struct Droplets: DrawnEffect {
        public var drops: Scatter = Scatter(spacing: 0.065, size: 0.006, density: 0.27, evenness: 0.3, levels: 3, growth: 1, life: 6)
        public var depth: Float = 1.4
        public var glass: metal_lens_glass = metal_lens_glass(curve: dielectric_water.index, index: 1.333, spread: 0)
        public var softness: Float = 0.15
        public var rimWidth: Float = 1
        public var rimColor: Color? = nil
        public var lighting: MaterialLighting = MaterialLighting(roughness: 0.20)

        public var drivers: EffectDriver { drops.drivers }
        public var authoredColors: Set<Color> { .stated(rimColor).union(lighting.glassLightColors) }
        public var degradesOnReduceTransparency: Bool { true }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let pixel = Float(frame.context.pixelLength)
            let side = max(pixel, Float(min(frame.bounds.size.width, frame.bounds.size.height)))
            let population = drops.record(at: frame.context.time)
            let scatter = population.elements
            let radius = max(pixel, scatter.size.value * scatter.size_spread.most * side)
            let deep = max(depth, 0)
            let body = lighting.glass(in: frame.context, lens: glass.held, transmission: .clear, thickness: deep, lift: deep * scatter.size.value * side, rim: max(rimWidth, 0) * pixel)
            let record = shader_glass_drops(drops: population, glass: body.record, softness: min(max(softness, 0), 1))
            let spread: Float = (1 - scatter.evenness) * scatter.spacing * exp2(Float(scatter.levels) - 1) * side
            let siteReach = drops.needsLight ? (radius + spread) * Float(2).squareRoot() : 0
            return body.draw(
                LiquidFunction.droplets, record, rim: frame.context.resolveColor(rimColor, fallback: \.border), images: drops.pictures(in: frame.bounds.size),
                reach: body.reach(height: deep * radius, minimum: siteReach))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LiquidDynamicsEffect.Droplets { public static var droplets: Self { Self() } }
