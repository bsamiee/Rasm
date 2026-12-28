internal import CoreGraphics
public import EffectsLayout
internal import Foundation
internal import Interface
public import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STYLES]

extension SurfaceEffect where Self == LayerBody {
    public static func styles(_ styles: LayerStyle..., outline: LayerOutline = .content) -> Self { Self(outline: outline, surface: nil, styles: styles) }

    public static var glowing: Self { .styles(.glow(radius: 6, opacity: 0.65), .innerGlow(radius: 6, opacity: 0.25)) }

    public static var meltingShapes: Self {
        let disc = LayerDrops(count: 1, radius: .share(0.09), orbit: 0, center: .pointer(resting: UnitPoint(x: 0.72, y: 0.5)), turnsPerSecond: .zero, spreadsPerSecond: 0)
        let rim = LayerStyle.stroke(RegionLine(thickness: 1.5)).with { rim in rim.ink = .regions([.theme(\.accent), .theme(\.selection)]) }
        return .styles(rim, outline: .figures([.rounded(.even(.share(0.045)), inset: .share(0.15)), .drops(disc)], flow: .share(0.027)))
    }

    public static var rimLight: Self { .styles(.rim(width: 4, facing: .degrees(-45), opacity: 0.85, mode: .blending_mode_code_add)) }

    public static var backlitIconTile: Self {
        Self(
            outline: .rounded(.even(.share(0.2)), inset: .share(0.04)),
            surface: LayerSurface(
                profile: LayerProfile(rise: 1, width: 1.5), material: .opaque(.theme(\.canvas)), backing: LayerBacking(thickness: 0), content: .color),
            styles: [.glow(radius: 30, opacity: 0.5), .rim(width: 1.5)])
    }
}

// --- [GLASS]

extension SurfaceEffect where Self == LayerBody {
    public static var clearGlass: Self {
        Self(
            outline: .rounded(),
            surface: LayerSurface(
                profile: LayerProfile(dome: .share(0.24), feather: 1.5), material: .glass(passing: SIMD3(0.86, 0.90, 0.95), dispersion: 2.5),
                backing: LayerBacking(thickness: .share(0.06), frost: 0.8)),
            styles: [.fill(opacity: 0.08), .stroke(RegionLine(thickness: 1.25), opacity: 0.32)])
    }

    public static var liquidLens: Self {
        let streak = LayerLamp(
            placement: .near(.tube(length: 240, radius: 3), at: .pointer(), height: 60, turn: .degrees(125)), intensity: 0.65)
        return Self(
            outline: .rounded(),
            surface: LayerSurface(
                profile: LayerProfile(rise: 14, width: .share(0.125), cornerShare: 1, center: .pointer()), material: .glass(passing: SIMD3(0.86, 0.90, 0.95), dispersion: 1.2),
                backing: LayerBacking(thickness: 14), lighting: LayerLighting(lamps: [.key, .fill, streak])),
            styles: [.fill(opacity: 0.06), .stroke(RegionLine(thickness: 0.75), opacity: 0.45)])
    }

    public static var enclosureBevel: Self {
        let lamps = [LayerLamp(placement: LayerLamp.key.placement, intensity: 0.8), LayerLamp(placement: LayerLamp.fill.placement, intensity: 0.35)]
        return Self(
            outline: .rounded(.even(18)),
            surface: LayerSurface(
                profile: LayerProfile(rise: 2.5, width: 2.5), material: .glass(dispersion: 0), backing: LayerBacking(thickness: 2.5), lighting: LayerLighting(lamps: lamps)),
            styles: [.fill(opacity: 0.06), .rim(width: 2.5, opacity: 0.33)])
    }

    public static var reliefSurface: Self {
        let lamp = LayerLamp(placement: .distant(toward: SIMD3(0.71, -0.71, 0.72), radius: .radians(0.15)), intensity: 0.4)
        return Self(
            outline: .content,
            surface: LayerSurface(
                front: .embossed(depth: 4, softness: 1.5), material: .glass(roughness: 0.33, dispersion: 0), backing: LayerBacking(thickness: 0, distance: 4),
                lighting: LayerLighting(lamps: [lamp])))
    }

    public static var flutedGlass: Self {
        Self(
            outline: .bounds,
            surface: LayerSurface(
                front: .ribbed(14, depth: 8, corners: LayerRibs.shouldered(1)), material: .glass(dispersion: 0),
                backing: LayerBacking(thickness: 2, distance: 8, frost: 1.5, legibility: 0.7)))
    }
}

// --- [LIQUIDS]

extension SurfaceEffect where Self == LayerBody {
    public static var organicLiquidGlass: Self {
        let drop = LayerDrops(count: 1, radius: .share(0.14), orbit: .share(0.175), center: .pointer(), turnsPerSecond: SIMD2(0.223, 0.175), spreadsPerSecond: 0)
        return Self(
            outline: .figures([.rounded(.even(.share(0.16)), inset: .share(0.11)), .drops(drop)], flow: 24),
            surface: LayerSurface(profile: LayerProfile(rise: 10, width: .share(0.14)), material: .glass(dispersion: 0), backing: LayerBacking(thickness: 10, distance: 10)),
            styles: [.shadow(radius: 12, offset: .zero), .fill(opacity: 0.1)])
    }

    public static var orbitingDrops: Self {
        Self(
            outline: .figures([.drops(LayerDrops())], flow: 14),
            surface: LayerSurface(profile: LayerProfile(rise: 18, width: 18), material: .glass(dielectric_water, dispersion: 0), backing: LayerBacking(thickness: 18)),
            styles: [.stroke(RegionLine())])
    }

    public static var droplets: Self {
        Self(
            surface: LayerSurface(
                front: .beaded(18, share: 0.2, grades: 4, contact: .degrees(75), flow: 1.5, bare: 1, life: 6), material: .glass(dielectric_water, dispersion: 0),
                backing: LayerBacking(thickness: 0, distance: 6)))
    }

    public static var volumetricJelly: Self {
        Self(
            outline: .rounded(.even(.share(0.36)), inset: .share(0.14)),
            surface: LayerSurface(
                profile: LayerProfile(rise: 16, width: .share(0.36), section: .round, stretch: CGSize(width: 1.08, height: 0.96)),
                front: .folded(78.5, along: 78.5, depth: 1.9, foldsPerSecond: SIMD2(0.477, -0.382)),
                material: .glass(dielectric_soda_lime_clear, over: 16, dispersion: 0).colored(.theme(\.accent), share: 0.25), backing: LayerBacking(thickness: 16)),
            styles: [.shadow(.black, radius: 6, offset: .zero, opacity: 0.22)])
    }
}

// --- [METALS]

extension SurfaceEffect where Self == LayerBody {
    public static func metallicCoat(_ metal: LayerMaterial = .brushedAluminum, opacity: Float = 0.45) -> Self {
        Self(
            outline: .content,
            surface: LayerSurface(
                profile: LayerProfile(dome: .share(0.07), center: .pointer()), front: .brushed(1.7, along: 25, depth: 0.05), material: metal,
                backing: LayerBacking(thickness: 0, opacity: opacity)))
    }
}

// --- [FINISHES]

extension SurfaceEffect where Self == LayerBody {
    public static func foil(_ relief: effect_foil_relief = .flat, stars: Scatter? = nil) -> Self {
        let sheet = LayerSurface(
            profile: LayerProfile(dome: .share(0.125), center: .pointer(resting: UnitPoint(x: 0.8, y: 0.7))), tilt: LayerTilt(rocking: 0.15), material: .opaque(.white),
            backing: LayerBacking(thickness: 0, opacity: 0))
        return Self(outline: .content, surface: sheet, foil: LayerFoil(relief: relief), flakes: stars.map { stars in LayerFlakes(scatter: stars, strength: 0.35, glint: 0, spike: 0) })
    }

    public static var glitter: Self {
        let sheet = LayerSurface(tilt: LayerTilt(toward: .pointer(), reach: 0.35), material: .opaque(.white), backing: LayerBacking(thickness: 0, opacity: 0))
        return Self(outline: .content, surface: sheet, flakes: LayerFlakes())
    }
}

// --- [FILMS]

extension SurfaceEffect where Self == DrivenEffect<LayerBody> {
    public static func soapFilm(_ micrometers: Following = .drainingFilm()) -> Self {
        let room = LayerRoom(sky: .white, horizon: .black, strip: .black, ground: 1, intensity: 6)
        let sheet = LayerSurface(material: .soapFilm, backing: LayerBacking(thickness: 0), lighting: LayerLighting(lamps: [], room: room))
        return LayerBody(outline: .bounds, surface: sheet).varying(\effect_layer_body.material.film_thickness, following: micrometers)
    }
}

extension Following {
    public static func drainingFilm(
        _ micrometers: ClosedRange<Double> = 0.013...0.7, swirl: Double = 0.5, holes: Double = 0.3, beads: Double = 0.25, changesPerSecond: Double = 0, seed: UInt32 = 0
    ) -> Self {
        let place = field_placement(basis: .side, origin: .init(), turn: .init())
        let (thinnest, thickest, steps) = (Float(max(micrometers.lowerBound, 0.001)), Float(max(micrometers.upperBound, 0.001)), (1...5).map { count in 0.013 * Float(count) })
        var eddies = field_noise()
        (eddies.place, eddies.basis, eddies.seed) = (place, .perlin, metal_seed_parameters(seed: seed, stream: "film eddies").hashed)
        (eddies.wavelength, eddies.distortion, eddies.stages, eddies.evolution) = (.init(x: 0.5, y: 0.35, z: 0), 0.9, 2, Float(max(changesPerSecond, 0)))
        eddies.octaves = metal_octaves_parameters(detail: 2, roughness: 0.45, lacunarity: 2, damping: 0, advection: 0, turn: 0)
        let discs = Scatter(spacing: 0.06, size: 0.008, density: Varying(holes), seed: seed, sizes: .logNormal(deviation: 0.7, within: 0.25...6), gains: .uniform(0.3...0.8))
        let drops = Scatter(spacing: 0.03, size: 0.004, density: Varying(beads), seed: seed, sizes: .logNormal(deviation: 0.4, within: 0.4...3))
        let thickness = Self(Self.linear(start: .top, end: .bottom).field, at: .steps(from: 0, to: 1) { share in thinnest * pow(thickest / thinnest, share) }, lane: .y)
            .combined(with: Self(Field(eddies), at: .steps(from: -2, to: 2) { share in exp2(Float(swirl) * (4 * share - 2)) }))
            .combined(with: Self(discs.covered(at: place, softness: 0, stream: "film holes")).inverted)
            .combined(.sum, with: Self(drops.covered(at: place, softness: 1, stream: "film beads")).scaled(from: 0, to: 0.5))
        let flat = zip(steps, steps.dropFirst()).flatMap { low, high in [FieldResponse.Knot(low, low), FieldResponse.Knot(high, low)] }
        return Self(thickness.field, at: flat + [.init(0.065, 0.065), .init(4, 4)], blend: .linear)
    }
}
