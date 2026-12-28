internal import Algorithms
internal import CoreGraphics
internal import EffectsLayout
internal import Foundation
public import Imaging
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LensFlare: RenderedEffect {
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
    public var shimmersPerSecond: Double = 0
    public var seed: UInt32 = 0

    private var looks: [ImageFlare] { [look] + lamps.compactMap(\.look) }

    public var drivers: EffectDriver {
        let moves = shimmersPerSecond != 0 || looks.contains { look in look.elements.contains { element in element.shimmer != 0 } }
        return lamps.reduce(moves ? .clock : []) { held, lamp in held.union(lamp.position.drivers) }
    }
    public var authoredColors: Set<Color> { Set(lamps.map(\.tint)) }

    private func flares(in frame: EffectFrame, scale pixels: CGFloat = 1) -> [ImageFlare] {
        let size = frame.bounds.size
        let unit = Float(frame.points(scale)) / Float(max(1, min(size.width, size.height)))
        let shown = lamps.prefix(Int(imaging_lamp_limit))
        let groups = [(look, shown.filter { lamp in lamp.look == nil })] + shown.compactMap { lamp in lamp.look.map { look in (look, [lamp]) } }
        return groups.filter { _, lamps in !lamps.isEmpty }.map { look, lamps in
            var drawn = look
            (drawn.flare.lens.pupil, drawn.flare.seconds) = (look.flare.lens.pupil.closed(), Float(frame.context.time))
            drawn.elements = look.elements.map { element in
                var row = element.scaled(by: unit)
                row.shimmer += Float(shimmersPerSecond)
                row.seed &+= seed
                return row
            }
            drawn.lamps = lamps.map { lamp in
                let (place, color) = (lamp.position.point(in: size, following: frame.context.interaction), frame.context.resolveLinearSRGB(lamp.tint))
                var source = imaging_lamp(
                    at: CGPoint(x: pixels * place.x, y: pixels * place.y), light: max(lamp.intensity, 0) * color.w * SIMD3(color.x, color.y, color.z), radius: max(unit * lamp.radius, 0))
                source.measured = min(max(lamp.measured, 0), 1)
                return source
            }
            drawn.shafts.lamp = drawn.lamps[0]
            return drawn
        }
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let flares = flares(in: frame)
        let seen = zip(flares, flares.map(\.elements.count).reductions(0, +)).flatMap { look, first in
            var flare = look.flare
            flare.elements = UInt32(look.elements.count)
            return look.lamps.map { lamp in effect_flare_lamp(flare: flare, lamp: lamp, first: UInt32(first)) }
        }
        return EffectDraw(
            effect_flare(lamps: UInt32(seen.count)), payload: Data(elements: seen) + Data(elements: flares.flatMap(\.elements)),
            reach: seen.contains { lamp in lamp.lamp.measured > 0 } ? frame.bounds.size : .zero, spread: .zero, dithers: true,
            refusal: flares.contains(where: \.readsTextures) ? .textureInputs : nil)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let flares = flares(in: frame, scale: 1 / frame.context.pixelLength)
        return try flares.contains(where: \.readsTextures)
            ? EffectLibrary.filter(Self.self, source: textures.content(), destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, graph throws(RenderingError) in
                let steps = try flares.dropLast().map { _ throws(RenderingError) in try graph.effectTexture(like: input, label: "Effects.Flare") }
                return zip(flares, zip([input] + steps, steps + [output])).map { flare, ends in
                    .plan(flare.plan(in: flare.lamps.contains { lamp in lamp.measured > 0 } ? input : nil, casting: input, over: ends.0, into: ends.1))
                }
            }
            : draw(in: frame).encode(textures, in: frame, into: &graph)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LensFlare {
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
    fileprivate func scaled(by unit: Float) -> Self {
        var scaled = self
        (scaled.size, scaled.width, scaled.softness, scaled.pitch) = (unit * size, unit * width, unit * softness, unit * pitch)
        scaled.offset *= unit
        return scaled
    }
}

extension imaging_lamp {
    internal init(at place: CGPoint, light: SIMD3<Float>, radius: Float) {
        self.init()
        anchor.position = .init(x: Float(place.x), y: Float(place.y))
        (self.light, self.radius) = (.init(light), radius)
    }
}
