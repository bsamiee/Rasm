internal import CoreGraphics
internal import Effects
internal import EffectsLayout
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [FIXTURES] ------------------------------------------------------------------------

let blank = Image(size: CGSize(width: 1, height: 1)) { _ in }
private let middle = CGPoint(x: 960, y: 540)
private let rim = LayerStyle.stroke(RegionLine(thickness: 1.5), color: .white)
private let joined = LayerOutline.joined([0.1, 0.3].map { origin in SurfaceRegion(CGRect(x: 1_920 * origin, y: 1_080 * origin, width: 576, height: 324), radius: 12) }, flow: 64)

private func clearGlass(frost: EffectLength, lamps: [LayerLamp]) -> LayerBody {
    .clearGlass.with { body in
        body.surface?.backing.frost = frost
        body.surface?.lighting = LayerLighting(lamps: lamps)
    }
}

// --- [WORKLOADS] -----------------------------------------------------------------------

extension Workload {
    @ListBuilder<Workload> static var layers: [Self] {
        Self(clearGlass(frost: 0, lamps: [.key]), "clear-glass-1-lamp").shows(light: 0.6...1.8, detail: 0.1...1.6, changed: 0.4...1)
        Self(clearGlass(frost: 0, lamps: [.key, .fill, LayerLamp(placement: .near(.sphere(radius: 24), at: .fixed(.center), height: 160), intensity: 1), .fill]), "clear-glass-4-lamps").shows(
            light: 0.6...1.8, detail: 0.1...1.6, changed: 0.4...1)
        Self(clearGlass(frost: 12, lamps: [.key]), "frosted-glass").shows(light: 0.6...1.8, detail: 0...0.5, changed: 0.4...1)
        Self(LayerBody.liquidLens, "liquid-lens").shows(light: 0.6...1.8, detail: 0.2...1.6, changed: 0.2...1)
        Self(LayerBody.enclosureBevel, "bevel").shows(light: 0.7...1.6, detail: 0.5...1.5, changed: 0.2...1)
        Self(LayerBody.reliefSurface, "embossed").with { relief in relief.subject = .cutout }.shows(light: 0.7...1.8, detail: 0.7...1.6, changed: 0.0005...1)
        Self(LayerBody.flutedGlass, "fluted-glass").shows(light: 0.5...1.5, detail: 0.05...1.2)
        Self(LayerBody.organicLiquidGlass, "liquid-glass").shows(light: 0.6...1.8, changed: 0.3...1)
        Self(LayerBody.orbitingDrops, "3-drops").shows(light: 0.98...1.02, detail: 0.97...1.03, changed: 0.0004...0.02)
        Self(LayerBody.droplets, "beaded").shows(light: 0.7...1.4, changed: 0.002...0.7)
        Self(LayerBody.styles(.shadow(radius: 4), outline: .figures([.beads(LayerBeads())], flow: 1.5)), "160-beads").shows(light: 0.9...1, detail: 0.9...1.1, changed: 0.0005...0.2)
        Self(LayerBody.volumetricJelly, "jelly").shows(light: 0.6...1.8, changed: 0.2...0.95)
        Self(LayerBody.meltingShapes, "melting-shapes").shows(detail: 0.95...1.1, changed: 0.0003...0.1)

        // --- [LIGHT]

        Self(LayerBody.rimLight, "rim-light").with { rim in rim.subject = .cutout }.shows(light: 1.0005...1.1, detail: 0.9...1.3, changed: 0.0005...0.02)
        Self(LayerBody.glowing, "glow").with { glow in glow.subject = .cutout }.shows(light: 1.0005...1.1, detail: 0.9...1.3, changed: 0.002...0.05)
        Self(LayerBody.backlitIconTile, "backlit-tile").with { tile in tile.subject = .cutout }.shows(light: 1...3, detail: 0.8...1.2, changed: 0.3...0.8)
        Self(IndirectLight(), "glow-32-points").shows(light: 1.001...3, detail: 0.9...1.6, changed: 0.1...1)
        Self(IndirectLight.neonLight, "neon-whole-side").shows(light: 1.001...4, detail: 0.5...2, changed: 0.1...1)
        Self(IndirectLight.bouncedLight, "bounce-14-points").shows(light: 0.5...1.6, detail: 0.5...1.6, changed: 0.1...1)

        // --- [FINISHES]

        let reliefs: KeyValuePairs<String, effect_foil_relief> = ["flat": .flat, "etched": .etched, "liquid": .liquid, "cracked-ice": .crackedIce, "spiral": .spiral, "sunburst": .sunburst]
        reliefs.map { name, relief in Self(LayerBody.foil(relief), "foil-\(name)").shows(light: 0.5...3, detail: 0.4...4, changed: 0.2...1) }
        Self(LayerBody.glitter, "glitter").shows(light: 0.7...1.8, detail: 0.95...3, changed: 0.002...0.8)
        Self(LayerBody.metallicCoat(), "brushed-metal").shows(light: 0.02...3, changed: 0.2...1)
        Self(SpecularSweep(), "sweep").shows(light: 1.001...1.6, changed: 0.02...0.95)
        Self(NeonTube(width: 24), "tube").shows(light: 1.0005...3, detail: 0.5...4, changed: 0.005...1)
        Self(BledInk(outline: .rounded(inset: .share(0.2)), stroke: 40), "bled-stroke").shows(light: 0.05...0.95, detail: 0.2...2, changed: 0.2...0.8)

        // --- [OUTLINES]

        Self(LayerBody(outline: joined, surface: nil, styles: [.fill(regions: [.stated(.blue), .stated(.red)]), rim]), "joined-fill").shows(light: 0.7...1.3, detail: 0.6...1.05, changed: 0.05...0.4)
        Self(LayerBody(outline: joined, surface: nil, styles: [.fill(carrying: 64), rim]), "joined-carrying").shows(light: 0.05...1.1, detail: 0.05...1.2, changed: 0.0005...0.98)
        Self("ants-along-a-picture") { stage in
            let disc = try await stage.disc { distance in SIMD4(Float16(distance), Float16(max(0, distance)), Float16(max(0, -distance)), distance < 0 ? 1 : 0) }
            return LayerBody(outline: .shape(.texture(disc), range: 0), surface: nil, styles: .ants())
        }.shows(light: 0.98...1.02, detail: 0.98...1.05, changed: 0.0003...0.01)
        Self(AlphaOutline(position: .center), "both-sides").with { outline in outline.subject = .cutout }.shows(light: 0.8...1.2, detail: 0.8...1.3, changed: 0.0005...0.05)
        Self(
            RegionSheet(
                groups: (0..<64).map { index in
                    let card = CGRect(x: 240 * CGFloat(index % 8) + 60, y: 135 * CGFloat(index / 8) + 27, width: 120, height: 81)
                    return RegionGroup(SurfaceRegion(card), style: RegionStyle(styles: [.fill(.white)]))
                }), "64-groups"
        ).with { sheet in sheet.costs = [.timed, .instructions] }.shows(light: 1.25...1.4, detail: 0.6...0.8, changed: 0.299...0.301)
    }

    // --- [BACKGROUNDS]

    @ListBuilder<Workload> static var backgrounds: [Self] {
        Self(
            PointGradient(
                points: [
                    .init(position: SIMD2(0.2, 0.25), color: .stated(.blue), orbit: SIMD2(0.05, -0.04)), .init(position: SIMD2(0.8, 0.3), color: .stated(.purple), orbit: SIMD2(-0.05, 0.04)),
                    .init(position: SIMD2(0.5, 0.8), color: .stated(.orange), orbit: SIMD2(-0.04, 0.05))
                ], turnsPerSecond: 0.064), "3-points"
        ).shows(light: 0.4...1.6, detail: 1e-5...0.5)
        Self(Limited<PointGradient>.ambientWash, "wash").shows(light: 0.75...1.4, detail: 0.7...0.8, changed: 0.8...1)
        Self(Backdrop<effect_background_studio>.studioSweep, "sweep").shows(light: 0.4...2, detail: 1e-5...0.5)
        Self(Backdrop<effect_background_curtains>.aurora, "aurora").shows(light: 0.02...4, detail: 1e-5...4)
        Self(Backdrop<effect_background_silk>.silk, "satin").shows(light: 0.02...4, detail: 1e-5...4)
        Self(Backdrop<effect_background_silk>.foldedColor.with { silk in silk.scale = 9 }, "folded-color").shows(light: 0.02...4, detail: 1e-5...4)
        Self(Backdrop<effect_background_strands>.lightThreads, "threads").shows(light: 0.02...4, detail: 1e-5...4)
        Self(Backdrop<effect_background_ridges>.layeredRidges, "mountains").shows(light: 0.02...4, detail: 1e-5...4)
        Self(Ornament(), "fine-stars").with { stars in stars.costs = [.timed, .instructions] }.shows(light: 0.02...4, detail: 1e-3...4)
        Self(Ornament.truchet, "truchet").shows(light: 0.02...4, detail: 1e-3...4)
        Self(Ornament.hexPulse.with { ornament in ornament.pulses = [0, 0.2].map { time in Ornament.Pulse(origin: SIMD2(0.3 + time, 0.7 - time), time: time) } }, "2-waves").shows(
            light: 1e-3...4, detail: 1e-3...4)
        Self(Ornament(pattern: unsafe .init(.grid), size: .share(0.125), ground: .clear, active: .white, upper: .white, lower: .white, behind: 1), "grid").shows(
            light: 0.7...2, detail: 0.7...1.1, changed: 0.0002...1)
        Self(NoiseField.themeBackdrop, "fractal").shows(light: 0.1...2, detail: 0.1...1.1, changed: 0.7...1)
        Self(NoiseField.plasma, "magic").shows(light: 0.2...2, detail: 0.1...1.2)
        Self(NoiseField.plasmaBands, "waves").shows(light: 0.2...2, detail: 0.1...1.2, changed: 0.2...1)
        Self(NoiseField.mist, "bent-and-shaded").shows(light: 0.9...2, detail: 0.1...1.05, changed: 0.3...1)
    }

    // --- [INTERFACE]

    @ListBuilder<Workload> static var interface: [Self] {
        Self(Limited<LayerBody>.pointerLight(at: .center), "pointer-light").shows(light: 1.00001...1.2, detail: 0.95...1.05, changed: 0.002...0.2)
        Self(Scrim(text: .white), "scrim").shows(light: 0.05...0.999, detail: 0.05...1.1, changed: 0.05...1)
        Self(Spotlight(outline: .region(SurfaceRegion(CGRect(x: 576, y: 324, width: 768, height: 432), radius: 12))), "region").shows(light: 0.15...0.7, detail: 0.1...0.8, changed: 0.7...0.95)
        Self(VoiceOrb(activity: VoiceActivity(state: .speaking, level: 0.6)), "speaking").shows(light: 0.5...2, detail: 0.3...1.1, changed: 0.05...0.98)
        Self(PixelLoupe(lenses: [.init(center: .at(middle), zoom: 8)]), "8-times").shows(light: 0.8...1.2, detail: 0.7...1.1, changed: 0.0005...0.5)
        Self(LiquidLevel(level: 0.55), "waves").shows(light: 0.4...1.6, detail: 0.3...1.1, changed: 0.4...0.75)
        Self(FrontMark.holdFill(0.6, from: .at(middle)), "hold-fill").shows(light: 0.4...1.8, detail: 0.2...1.1, changed: 0.05...0.98)
        Self("scan-over-a-picture") { stage in
            FrontMark.scanReveal(0.5, over: .texture(try await stage.disc { distance in SIMD4(Float16(max(0, 1 - abs(distance))), distance < 0 ? 1 : 0, 0, 1) }))
        }.shows(light: 0.3...2, detail: 0.3...1.5, changed: 0.001...1)
    }
}
