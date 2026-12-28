internal import CoreGraphics
internal import Effects
internal import EffectsLayout
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [GLASS]

private let flint = metal_lens_glass(curve: dielectric_n_sf11.index, index: 0, spread: 2.5)

private let glasses = [
    EffectCase(GlassEffect.Clear(refraction: .dome(glass: flint), frost: 0), ["frost": "0"], answer: changes(light: 0.6...1.8, detail: 0.1...1.6, touched: 0.4...1, balance: 0.1...1.8)),
    EffectCase(GlassEffect.Clear(refraction: .dome(glass: flint), frost: 12), ["frost": "12"], answer: changes(light: 0.6...1.8, detail: 0...0.5, touched: 0.4...1, balance: 0.1...1.8)),
    EffectCase(GlassEffect.Lens(thickness: 28), answer: changes(light: 0.6...1.8, detail: 0.2...1.6, touched: 0.2...1)),
    EffectCase(GlassEffect.Bevel(), answer: changes(light: 0.7...1.6, detail: 0.5...1.5, touched: 0.2...1)),
    EffectCase(GlassEffect.Relief(), over: .cutout, answer: changes(light: 0.7...1.8, detail: 0.7...1.6, touched: 0.0005...1, balance: 0.6...1.6))
]

private let ribProfiles: KeyValuePairs<String, (crown: Float, shoulder: Float)> = ["rounded": (0, 1), "reeded": (1, 1), "block": (0, 0.28)]

private let ribs = ribProfiles.map { profile, rib in
    EffectCase(FlutedGlassEffect(crown: rib.crown, shoulder: rib.shoulder), ["profile": profile], answer: changes(light: 0.5...1.5, detail: 0.05...1.2, balance: 0.4...1.6))
}

private let bodies = [
    EffectCase(LiquidDynamicsEffect.OrganicGlass(), answer: changes(light: 0.6...1.8, touched: 0.3...1, balance: 0.4...1.8)),
    EffectCase(LiquidDynamicsEffect.OrbitingDrops(), answer: changes(light: 0.98...1.02, detail: 0.97...1.03, touched: 0.0004...0.02, balance: 0.97...1.03)),
    EffectCase(LiquidDynamicsEffect.Droplets(), answer: changes(light: 0.7...1.4, touched: 0.002...0.7)),
    EffectCase(LiquidDynamicsEffect.Jelly(), answer: changes(light: 0.6...1.8, touched: 0.2...0.95, balance: 0.4...1.8)),
    EffectCase(LiquidDynamicsEffect.Caustics(), answer: changes(light: 0.7...1.5, detail: 0.2...2, touched: 0.8...1))
]

// --- [LIGHT]

private let wash = LightingEffect.AmbientWash()

private let lights = [
    EffectCase(LightingEffect.RimLight(), over: .cutout, answer: changes(light: 1.0005...1.1, detail: 0.9...1.3, touched: 0.0005...0.02)),
    EffectCase(
        LightingEffect.LayerStyles(outerGlow: .init(radius: 6, opacity: 0.65), innerGlow: .init(radius: 6, opacity: 0.25)), over: .cutout,
        answer: changes(light: 1.0005...1.1, detail: 0.9...1.3, touched: 0.002...0.05)),
    EffectCase(LightingEffect.BacklitIconTile(), over: .cutout, answer: changes(light: 1...3, detail: 0.8...1.2, touched: 0.3...0.8, balance: nil)),
    EffectCase(wash) { source, output in
        let kept = 1 - Float(wash.intensity)
        return changes(light: 0.75...1.4, detail: 0.7...0.8, touched: 0.8...1, balance: nil)(source, output) + [
            Claim("share of the picture's texture under the wash", output.kept(of: source), in: (kept - 0.02)...(kept + 0.02))
        ]
    }, EffectCase(LightingEffect.RadianceCascades(), answer: changes(light: 1.001...3, detail: 0.9...1.6, touched: 0.1...1)),
    EffectCase(LightingEffect.IndirectLighting(), answer: changes(light: 1.001...3, detail: 0.9...1.6, touched: 0.1...1))
]

// --- [FINISHES]

private let reliefs: KeyValuePairs<String, shader_foil_relief> = ["flat": .flat, "etched": .etched, "liquid": .liquid, "crackedIce": .crackedIce, "spiral": .spiral, "sunburst": .sunburst]

private let foils = reliefs.map { name, relief in
    EffectCase(SurfaceFinishEffect.Foil(relief: relief, stars: .foilStars), ["pattern": name], answer: changes(light: 0.7...3, detail: 0.4...4, touched: 0.2...1, balance: nil))
}

private let coat = SurfaceFinishEffect.MetallicCoat(.brushedAluminum)

private let finishes = [
    EffectCase(SurfaceFinishEffect.Glitter(), answer: changes(light: 1.0001...1.8, detail: 0.95...3, touched: 0.002...0.8)),
    EffectCase(coat, ["preset": "brushedAluminum"]) { source, output in
        let kept = 1 - coat.highlightStrength
        return [
            Claim("share of the picture's texture under the coat", output.kept(of: source), in: (kept - 0.02)...(kept + 0.02)),
            Claim("light of the coat", (output.light - kept * source.light) / coat.highlightStrength, in: 0.02...3)
        ]
    }, EffectCase(SurfaceFinishEffect.SpecularSweep(), answer: changes(light: 1.001...1.6, touched: 0.02...0.95, balance: nil)),
    EffectCase(SurfaceFinishEffect.PointGlare(), answer: changes(light: 1.0001...1.2, detail: 0.9...1.2, touched: 0.001...0.4))
]

// --- [OUTLINES]

private let extent = CGSize(width: Resolution.fullHD.width, height: Resolution.fullHD.height)
private let rim = LayerStyle.stroke(RegionLine(thickness: 1.5), color: .white)
private let marker = Image(size: CGSize(width: 1, height: 1)) { _ in }
private let distances: KeyValuePairs<String, (picture: DistancePicture, range: CGFloat)> = ["signed": (.signed, 0), "normalized": (.normalized(range: 8), 8)]

private func region(_ origin: CGFloat, _ share: CGFloat) -> SurfaceRegion {
    SurfaceRegion(CGRect(x: origin * extent.width, y: origin * extent.height, width: share * extent.width, height: share * extent.height), radius: 12)
}

private let strokePositions: KeyValuePairs<String, shader_stroke_position> = ["inside": .inside, "center": .center, "outside": .outside]

private let carried: LayerStyle = {
    var style = LayerStyle.fill(.white)
    style.ink = .content(pull: 64)
    return style
}()

private let joints: [EffectCase] = {
    let joined = LayerOutline.joined([region(0.1, 0.3), region(0.3, 0.3)], flow: 64)
    return [
        EffectCase(
            LayerBody(outline: joined, surface: nil, styles: [.fill(regions: [.blue, .red]), rim]), ["variant": "joined"],
            answer: changes(light: 0.7...1.3, detail: 0.6...1.05, touched: 0.05...0.4, balance: 0.3...1.4)),
        EffectCase(
            LayerBody(outline: joined, surface: nil, styles: [carried, rim]), ["variant": "carried"], answer: changes(light: 0.05...1.1, detail: 0.05...1.2, touched: 0.0005...0.98, balance: nil))
    ]
}()

private let ants = distances.map { name, stated in
    EffectCase(
        LayerBody(outline: .shape(marker, range: stated.range), surface: nil, styles: .ants()), ["variant": "ants", "distance": name],
        reading: { surfaces throws(RenderingError) in try stated.picture.mask(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0) },
        answer: changes(light: 0.98...1.02, detail: 0.98...1.05, touched: 0.0003...0.01, balance: 0.97...1.03))
}

private let outlined = strokePositions.map { name, position in
    let outline = AlphaOutline(position: position)
    return EffectCase(outline, ["position": name], over: .cutout) { source, output in
        let texels = Float(source.texels.values.count)
        let ring = 2 * (Float.pi * source.mean().w * texels).squareRoot() * Float(outline.width.value) / texels
        return [Claim("area of the outline against its length times its width", output.share(differingFrom: source) / ring, in: 0.8...2)]
    }
}

private let gauges = [Float(0.35), 1.6].map { value in
    EffectCase(
        RadialGaugeEffect(value: value, range: 0...1, width: 0.12, ramp: [.cyan, .blue, .purple], track: .gray.opacity(0.3), tickCount: 24, tickLength: 0.05, glowRadius: 0.05, glowOpacity: 0.5),
        ["value": "\(value)"], answer: changes(light: 0.7...1.4, detail: 0.6...1.1, touched: 0.02...0.7, balance: 0.4...1.4))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerLayers() { registerEffects(glasses + ribs + bodies + lights + foils + finishes + joints + ants + outlined + gauges) }
