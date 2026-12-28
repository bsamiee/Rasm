internal import Algorithms
internal import CoreGraphics
internal import EffectsLayout
internal import Foundation
public import Imaging
internal import ImagingLayout
internal import MemberwiseInit
internal import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LensFlare: DrawnEffect {
    @MemberwiseInit(.public) public struct Lamp: Equatable, Sendable {
        public var position: LayerPosition = .pointer(resting: UnitPoint(x: 0.3, y: 0.4))
        public var intensity: Float = 1
        public var tint: Color = .white
        public var radius: Float = 0.0533
        public var measured: Float = 0
        public var look: ImageFlare? = nil
    }

    public var lamps: [Lamp] = [Lamp()]
    public var look: ImageFlare = .classic
    public var scale: EffectLength = .share(1)
    public var shimmerRate: Float = 0
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { lamps.reduce(shimmerRate == 0 ? [] : .clock) { held, lamp in held.union(lamp.position.drivers) } }
    public var authoredColors: Set<Color> { Set(lamps.map(\.tint)) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let size = frame.bounds.size
        let unit = Float(frame.points(scale)) / Float(max(1, min(size.width, size.height)))
        let looks = [look] + lamps.compactMap(\.look)
        let (firstColors, firstRows) = (looks.map(\.colors.count).reductions(0, +), looks.map(\.elements.count).reductions(0, +))
        let placed = zip(looks, firstColors).flatMap { look, first in look.elements.map { element in element.placed(scaledBy: unit, colorsFrom: UInt32(first)) } }
        let rows = placed.enumerated().map { index, element in
            var row = element
            row.shimmer += Float(frame.context.time) * shimmerRate
            row.seed = metal_seed_parameters(seed: Int32(bitPattern: seed), draw: UInt32(index), stream: "lens-flare")
            return row
        }
        let owned = lamps.map { lamp in lamp.look == nil ? 0 : 1 }.reductions(0, +).dropFirst()
        let seen = zip(lamps, owned).prefix(Int(imaging_lamp_limit)).map { lamp, own in
            let place = lamp.look == nil ? 0 : own
            let color = frame.context.resolveLinearSRGB(lamp.tint)
            var flare = looks[place].flare
            (flare.lens.pupil, flare.elements) = (flare.lens.pupil.closed(), UInt32(looks[place].elements.count))
            var source = imaging_lamp(
                at: lamp.position.point(in: size, following: frame.context.interaction), light: max(lamp.intensity, 0) * color.w * SIMD3(color.x, color.y, color.z), radius: max(unit * lamp.radius, 0))
            source.measured = min(max(lamp.measured, 0), 1)
            return effect_flare_lamp(flare: flare, lamp: source, first: UInt32(firstRows[place]))
        }
        let readsTextures = looks.contains { look in look.glass != nil || look.ghosts != nil || look.shafts != nil }
        return EffectDraw(
            effect_flare(colors: UInt32(firstColors.last ?? 0), lamps: UInt32(seen.count)), payload: Data(elements: looks.flatMap(\.colors)) + Data(elements: seen) + Data(elements: rows),
            reach: seen.contains { lamp in lamp.lamp.measured > 0 } ? size : .zero, spread: .zero, dithers: true, refusal: readsTextures ? .textureInputs : nil)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LensFlare {
    public static var lensFlare: Self { Self() }

    public static func pointGlare(radius: EffectLength = 120, arms: Int = 6) -> Self {
        var look = ImageFlare()
        look.flare.lens.pupil = Lens_pupil(blades: 7)
        var star = imaging_flare_element(.star, size: 1, light: SIMD3(repeating: 0.6))
        (star.spikes, star.sharpness, star.falloff) = (UInt32(max(arms, 1)), 18, 2)
        look.elements = [imaging_flare_element(.glow, size: 1 / 6)] + (arms > 0 ? [star] : [])
        return Self(lamps: [LensFlare.Lamp(position: .pointer(), intensity: 0.6, radius: 1 / 24)], look: look, scale: radius)
    }
}

extension imaging_flare_element {
    fileprivate func placed(scaledBy unit: Float, colorsFrom first: UInt32) -> Self {
        var placed = self
        (placed.size, placed.width, placed.softness, placed.pitch) = (unit * size, unit * width, unit * softness, unit * pitch)
        placed.offset *= unit
        placed.colors.first += first
        return placed
    }
}

extension imaging_lamp {
    internal init(at place: CGPoint, light: SIMD3<Float>, radius: Float) {
        self.init()
        anchor.position = .init(x: Float(place.x), y: Float(place.y))
        (self.light, self.radius) = (.init(light), radius)
    }
}
