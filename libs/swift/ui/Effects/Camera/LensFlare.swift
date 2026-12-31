internal import Algorithms
internal import Containers
internal import CoreGraphics
internal import EffectsLayout
internal import Encoding
public import Imaging
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LensFlare: RenderedEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Lamp: Equatable, Sendable {
        public var position: LayerPosition = .pointer(resting: UnitPoint(x: 0.3, y: 0.4))
        public var intensity: Float = 1
        public var tint: EffectColor = .white
        public var radius: Float? = nil
        public var measured: Float = 0
        public var look: ImageFlare? = nil
    }

    public var lamps: [Lamp] = [Lamp()]
    public var look: ImageFlare = .classic
    public var scale: EffectLength = .share(1)
    public var shimmersPerSecond: Double = 0
    public var seed: UInt32 = 0

    public var drivers: EffectDriver {
        let moves = shimmersPerSecond != 0 || lamps.contains { lamp in (lamp.look ?? look).elements.contains { element in element.shimmer != 0 } }
        return lamps.reduce(moves ? .clock : []) { held, lamp in held.union(lamp.position.drivers) }
    }

    public var authoredColors: [EffectColor] { lamps.map(\.tint) }

    private var groups: [(look: ImageFlare, lamps: ArraySlice<Lamp>)] { lamps.chunked { one, next in one.look == next.look }.map { lamps in (lamps.first?.look ?? look, lamps) } }

    private var excess: RenderingError? {
        let looks = groups.lazy.compactMap { look, _ -> RenderingError.Refusal? in
            .count(look.elements.count, within: 0...Int(imaging_flare_element_limit), at: "look.elements", of: "elements")
                ?? .count(Int(look.ghosts.count), within: 0...Int(imaging_ghost_limit), at: "look.ghosts", of: "ghosts")
        }
        let crowded = RenderingError.Refusal.count(lamps.count, within: 0...Int(imaging_lamp_limit), at: "lamps") ?? looks.first
        return crowded.map(RenderingError.refused)
    }

    private func flares(in frame: EffectFrame, per pitch: CGSize = CGSize(width: 1, height: 1), from corner: SIMD2<Float> = .zero) -> [ImageFlare] {
        let size = frame.bounds.size
        let unit = Float(frame.points(scale) / frame.shortSide)
        return groups.map { look, lamps in
            var drawn = look
            (drawn.flare.lens, drawn.flare.seconds) = (look.flare.lens.stopped(over: frame.pixels), Float(frame.context.time))
            drawn.elements = look.elements.map { element in
                var row = element.scaled(by: unit)
                row.shimmer = frame.context.reduceHighlightingEffects ? 0 : row.shimmer + Float(shimmersPerSecond)
                row.seed &+= seed
                return row
            }
            let seen = look.elements.isEmpty && look.glass.count >= 2 ? imaging_lamp.sun : .disc
            drawn.lamps = lamps.map { lamp in
                let place = lamp.position.point(in: size, following: frame.context.decorativeInteraction)
                let light = SIMD3<Float>(lamp.tint.sRGB(in: frame.context).shone(by: lamp.intensity)) * SIMD3<Float>(seen.light)
                var source = imaging_lamp(
                    at: CGPoint(x: (place.x + CGFloat(corner.x)) / pitch.width, y: (place.y + CGFloat(corner.y)) / pitch.height), light: light, radius: unit * (lamp.radius ?? seen.radius))
                source.measured = lamp.measured
                return source
            }
            return drawn
        }
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw {
        switch excess {
        case let error?: return EffectDraw.unchanged.refused(by: error)
        case nil: break
        }
        let flares = flares(in: frame)
        let starts = flares.reductions(0) { (start: Int, look: ImageFlare) in start + look.elements.count }
        let seen = zip(flares, starts).flatMap { look, first in
            var flare = look.flare
            flare.elements = UInt32(look.elements.count)
            return look.lamps.map { lamp in effect_flare_lamp(flare: flare, lamp: lamp, first: UInt32(first)) }
        }
        return EffectDraw(
            effect_flare(lamps: UInt32(seen.count)), payload: RecordRows(seen) + RecordRows(flares.flatMap(\.elements)),
            reach: seen.contains { lamp in lamp.lamp.measured > 0 } ? frame.bounds.size : .zero, spread: .zero, dithers: true,
            refusal: flares.contains(where: \.readsTextures) ? .textureInputs : nil)
    }

    // --- [TEXTURES]

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let flares = try traced(in: frame)
        switch (flares.isEmpty, frame.held) {
        case (true, _): return try reach(of: draws(in: frame), in: frame)
        case (false, nil): return .whole
        case (false, let survey?):
            let reaches = try flares.map { flare throws(RenderingError) in try flare.plan(size: frame.pixels, reading: .expected([.scene, .before]), halved: survey.halvings).reach }
            return reaches.reduce(PictureWindows.Reach.zero, +)
        }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let flares = try traced(in: frame)
        try flares.isEmpty ? draw(in: frame).encode(textures, in: frame, into: &graph) : trace(flares, textures, in: frame, into: &graph)
    }

    private func trace(_ flares: [ImageFlare], _ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (survey, part) = (frame.survey, frame.part ?? (.init(), .init()))
        let scene = try survey.flatMap { survey throws(RenderingError) in try textures.standing(Self.self, [imaging_flare_role.scene: .rgba16Float], size: survey.small, in: graph)[.scene] }
        try textures.filter(in: frame, into: &graph) { input, output, graph throws(RenderingError) in
            let kept = survey?.isTaken == true ? try scene.map { scene throws(RenderingError) in try ImagePresentation.copy(input, into: scene) } ?? [] : []
            let path = try textures.with { held in held.destination = output }.path(from: input, passes: flares.count) { count throws(RenderingError) in
                try (0..<count).map { _ throws(RenderingError) in try graph.effectTexture(like: input, label: "Effects.Flare") }
            }
            let seen = frame.held == nil ? input : scene ?? input
            let drawn: [Pass] = zip(flares, path.adjacentPairs()).map { flare, ends in
                .plan(
                    flare.plan(reading: [.scene: .texture(seen), .before: .texture(ends.0)], halved: frame.held?.halvings ?? 0, from: part.origin, in: part.whole, writing: [.light: .texture(ends.1)]))
            }
            return kept + drawn
        }
    }

    private func traced(in frame: EffectFrame) throws(RenderingError) -> [ImageFlare] {
        try excess?.raise()
        let flares = flares(in: frame, per: frame.pixelSize, from: frame.margin.lowHalf).map(\.held)
        let isTraced = flares.contains { flare in flare.readsTextures || frame.survey != nil && flare.lamps.contains { lamp in lamp.measured > 0 } }
        return isTraced ? flares : []
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LensFlare {
    public static func pointGlare(radius: EffectLength = 120, arms: Int = 6) -> Self {
        var look = ImageFlare()
        look.flare.lens.pupil = imaging_lens_pupil(blades: 7)
        var star = imaging_flare_element(.star, size: 1, light: SIMD3(repeating: 0.6))
        (star.spikes, star.sharpness, star.falloff) = (UInt32(clamping: arms), 18, 2)
        look.elements = [imaging_flare_element(.glow, size: 1 / 6)] + (arms > 0 ? [star] : [])
        return Self(lamps: [LensFlare.Lamp(position: .pointer(), intensity: 0.6, radius: 1 / 24)], look: look, scale: radius)
    }
}

extension imaging_lamp {
    init(at place: CGPoint, light: SIMD3<Float>, radius: Float) {
        self.init()
        anchor.position = .init(x: Float(place.x), y: Float(place.y))
        (self.light, self.radius) = (.init(light), radius)
    }
}
