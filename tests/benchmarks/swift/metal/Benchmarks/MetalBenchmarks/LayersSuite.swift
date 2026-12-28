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

private let lamps = [LayerLamp.key, .fill, LayerLamp(placement: .near(.sphere(radius: 24), at: .fixed(.center), height: 160), intensity: 1), LayerLamp(placement: LayerLamp.key.placement, intensity: 0.5)]

private func clearGlass(frost: EffectLength = 0, lamps count: Int = 2) -> LayerBody {
    .clearGlass.with { body in
        body.surface?.backing.frost = frost
        body.surface?.lighting = LayerLighting(lamps: Array(lamps.prefix(count)))
    }
}

private let glasses =
    [1, 2, 4].map { count in
        EffectCase(
            clearGlass(lamps: count), ["variant": "clearGlass", "frost": "0", "lamps": "\(count)"], answer: changes(light: 0.6...1.8, detail: 0.1...1.6, touched: 0.4...1, balance: 0.1...1.8))
    } + [
        EffectCase(
            clearGlass(frost: 12), ["variant": "clearGlass", "frost": "12", "lamps": "2"], answer: changes(light: 0.6...1.8, detail: 0...0.5, touched: 0.4...1, balance: 0.1...1.8)),
        EffectCase(LayerBody.liquidLens, ["variant": "liquidLens"], answer: changes(light: 0.6...1.8, detail: 0.2...1.6, touched: 0.2...1)),
        EffectCase(LayerBody.enclosureBevel, ["variant": "enclosureBevel"], answer: changes(light: 0.7...1.6, detail: 0.5...1.5, touched: 0.2...1)),
        EffectCase(LayerBody.reliefSurface, ["variant": "reliefSurface"], over: .cutout, answer: changes(light: 0.7...1.8, detail: 0.7...1.6, touched: 0.0005...1, balance: 0.6...1.6)),
        EffectCase(LayerBody.flutedGlass, ["variant": "flutedGlass"], answer: changes(light: 0.5...1.5, detail: 0.05...1.2, balance: 0.4...1.6))
    ]

private let bodies = [
    EffectCase(LayerBody.organicLiquidGlass, ["variant": "organicLiquidGlass"], answer: changes(light: 0.6...1.8, touched: 0.3...1, balance: 0.4...1.8)),
    EffectCase(LayerBody.orbitingDrops, ["variant": "orbitingDrops"], answer: changes(light: 0.98...1.02, detail: 0.97...1.03, touched: 0.0004...0.02, balance: 0.97...1.03)),
    EffectCase(LayerBody.droplets, ["variant": "droplets"], answer: changes(light: 0.7...1.4, touched: 0.002...0.7)),
    EffectCase(LayerBody.volumetricJelly, ["variant": "volumetricJelly"], answer: changes(light: 0.6...1.8, touched: 0.2...0.95, balance: 0.4...1.8)),
    EffectCase(Caustics(), answer: changes(light: 0.7...1.5, detail: 0.2...2, touched: 0.8...1))
]

// --- [LIGHT]

private let wash = Limited<PointGradient>.ambientWash

private let lights = [
    EffectCase(LayerBody.rimLight, ["variant": "rimLight"], over: .cutout, answer: changes(light: 1.0005...1.1, detail: 0.9...1.3, touched: 0.0005...0.02)),
    EffectCase(
        LayerBody.glowing, ["variant": "glowing"], over: .cutout,
        answer: changes(light: 1.0005...1.1, detail: 0.9...1.3, touched: 0.002...0.05)),
    EffectCase(LayerBody.backlitIconTile, ["variant": "backlitIconTile"], over: .cutout, answer: changes(light: 1...3, detail: 0.8...1.2, touched: 0.3...0.8, balance: nil)),
    EffectCase(wash) { source, output in
        let kept = 1 - Float(wash.limit.mix.value)
        return changes(light: 0.75...1.4, detail: 0.7...0.8, touched: 0.8...1, balance: nil)(source, output) + [
            Claim("share of the picture's texture under the wash", output.kept(of: source), in: (kept - 0.02)...(kept + 0.02))
        ]
    }, EffectCase(IndirectLight(), ["variant": "glowingSources"], answer: changes(light: 1.001...3, detail: 0.9...1.6, touched: 0.1...1)),
    EffectCase(IndirectLight.bouncedLight, ["variant": "bouncedLight"], answer: changes(light: 0.5...1.6, detail: 0.5...1.6, touched: 0.1...1))
]

// --- [FINISHES]

private let reliefs: KeyValuePairs<String, effect_foil_relief> = ["flat": .flat, "etched": .etched, "liquid": .liquid, "crackedIce": .crackedIce, "spiral": .spiral, "sunburst": .sunburst]

private let foils = reliefs.map { name, relief in
    EffectCase(LayerBody.foil(relief), ["variant": "foil", "relief": name], answer: changes(light: 0.7...3, detail: 0.4...4, touched: 0.2...1, balance: nil))
}

private let finishes = [
    EffectCase(LayerBody.glitter, ["variant": "glitter"], answer: changes(light: 1.0001...1.8, detail: 0.95...3, touched: 0.002...0.8)),
    EffectCase(LayerBody.metallicCoat, ["variant": "metallicCoat"], answer: changes(light: 0.02...3, touched: 0.2...1, balance: nil)),
    EffectCase(SpecularSweep(), answer: changes(light: 1.001...1.6, touched: 0.02...0.95, balance: nil)),
    EffectCase(NeonTube(width: 24), answer: changes(light: 1.0005...3, detail: 0.5...4, touched: 0.005...1, balance: nil)),
    EffectCase(BledInk(outline: .rounded(inset: .share(0.2)), stroke: 40), answer: changes(light: 0.05...0.95, detail: 0.2...2, touched: 0.2...0.8, balance: nil))
]

// --- [OUTLINES]

private let rim = LayerStyle.stroke(RegionLine(thickness: 1.5), color: .white)
private let distances: KeyValuePairs<String, (picture: DistancePicture, range: CGFloat)> = ["signed": (.signed, 0), "normalized": (.normalized(range: 8), 8)]

private let strokePositions: KeyValuePairs<String, AlphaOutline.Position> = ["inside": .inside, "center": .center, "outside": .outside]

private let joints: [EffectCase] = {
    let joined = LayerOutline.joined([0.1, 0.3].map { origin in SurfaceRegion(Resolution.fullHD.part(from: origin, spanning: 0.3), radius: 12) }, flow: 64)
    return [
        EffectCase(
            LayerBody(outline: joined, surface: nil, styles: [.fill(regions: [.blue, .red]), rim]), ["variant": "joined"],
            answer: changes(light: 0.7...1.3, detail: 0.6...1.05, touched: 0.05...0.4, balance: 0.3...1.4)),
        EffectCase(
            LayerBody(outline: joined, surface: nil, styles: [.fill(carrying: 64), rim]), ["variant": "carried"], answer: changes(light: 0.05...1.1, detail: 0.05...1.2, touched: 0.0005...0.98, balance: nil))
    ]
}()

private let ants = distances.map { name, stated in
    EffectCase(
        LayerBody(outline: .shape(blankImage, range: stated.range), surface: nil, styles: .ants()), ["variant": "ants", "distance": name],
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

private let sheet: EffectCase = {
    let cell = Resolution.fullHD.part(from: 0, spanning: 1 / 8)
    let cards = (0..<64).map { index in cell.offsetBy(dx: CGFloat(index % 8) * cell.width, dy: CGFloat(index / 8) * cell.height).insetBy(dx: cell.width / 4, dy: cell.height / 5) }
    return EffectCase(RegionSheet(groups: cards.map { card in RegionGroup(SurfaceRegion(card), style: RegionStyle(styles: [.fill(.white)])) }), ["groups": "\(cards.count)"]) { source, output in
        [
            Claim("share of texels a card fills", output.share { texel in texel.rgb.min() > 0.999 }, in: 0.299...0.301),
            Claim("share of texels changed", output.share(differingFrom: source), in: 0.299...0.301)
        ]
    }
}()

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerLayers() { registerEffects(glasses + bodies + lights + foils + finishes + joints + ants + outlined + gauges + [sheet]) }
