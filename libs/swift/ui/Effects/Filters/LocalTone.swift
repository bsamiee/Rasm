internal import Color
internal import Encoding
internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LocalTone: RenderedEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Detail: Equatable, Sendable {
        public var width: EffectLength
        public var gain: Float
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Haze: Equatable, Sendable {
        @DefaultedCodable @MemberwiseInit(.public) public struct Depth: Equatable, Sendable {
            public var distances: FieldPicture
            public var density: Float
            public var refinement: GuidedFilter? = nil
        }

        public var strength: Float
        public var air: SIMD3<Float>? = nil
        public var minimumTransmission: Float = 0.1
        public var depth: Depth? = nil
    }

    public var details: [Detail] = []
    public var contrast: SIMD2<Float> = .one
    public var lift: SIMD2<Float> = .zero
    public var shadows: Float = 0
    public var highlights: Float = 0
    public var edge: Float = 0.75
    public var noise: Float = 0.02
    public var range: ClosedRange<Float> = -9...6
    public var area: EffectLength = .share(0.125)
    public var haze: Haze? = nil

    public var drivers: EffectDriver { [haze?.depth?.distances, haze?.depth?.refinement?.guide].compactMap(\.self).drivers }

    private func tone(luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights) -> imaging_local_tone {
        imaging_local_tone(
            contrast: contrast, lift: lift, detail: 1 - SIMD2(shadows, highlights), edge: edge, noise: noise, range: range,
            haze: haze.map { haze in .init(removing: haze.strength, air: haze.air ?? .one, minimumTransmission: haze.minimumTransmission) } ?? .init(), luminance: luminance)
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let surround = details.map { detail in frame.points(detail.width) }.max() ?? 0
        let side = max(Double(min(frame.bounds.width, frame.bounds.height)), Double(frame.context.pixelLength))
        let record = imaging_nearby_tone(tone: tone(), radius: Float(surround), gain: details.first?.gain ?? 0)
        return EffectDraw(
            record, reach: .square(record.held.radius), spread: .zero, dithers: true, refusal: haze == nil ? nil : .textureInputs,
            refusals: unsafe imaging_tone_by_area.refusals(of: frame.points(area) / side, at: \.area))
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let side = Double(min(source.width, source.height)) * Double(frame.context.pixelLength)
        let share = { (length: EffectLength) in Float(frame.points(length) / side) }
        let gains = details.map { detail in imaging_detail_gain(width: share(detail.width), gain: detail.gain).held }
        let tone = tone(luminance: frame.context.luminance(of: source)).held
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, graph throws(RenderingError) in
            let distances = try graph.texture(laying: haze?.depth?.distances.holding(.data), over: textures, in: frame)
            let veil = try distances.flatMap { distances throws(RenderingError) in try haze?.depth?.veil(from: distances, over: input, of: textures, in: frame, into: &graph) }
            let measures = [imaging_local_tone_role.depth: veil == nil ? distances : nil, .veil: veil?.texture].compactMapValues(\.self)
            return (veil?.passes ?? []) + [
                .plan(
                    tone.plan(
                        of: input, gains: gains, area: unsafe imaging_tone_by_area.held(share(area), at: \.area), density: haze?.depth?.density ?? 0, measuresAir: haze?.air == nil, reading: measures,
                        into: output))
            ]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LocalTone {
    public static func clarity(_ gain: Float = 0.4, radius: EffectLength = 8) -> Self { Self(details: [.init(width: radius.scaled(by: 0.5), gain: gain), .init(width: radius, gain: 0)]) }
}

extension LocalTone.Haze.Depth {
    fileprivate func veil(
        from distances: any MTLTexture, over scene: any MTLTexture, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture)? {
        try refinement.map { refinement throws(RenderingError) in
            let stated = try graph.effectTexture(like: distances, format: .r16Float, label: "Effects.Veil")
            let refined = try graph.effectTexture(like: distances, format: .r16Float, label: "Effects.Veil.Refined")
            let smoothing = refinement.filter(in: frame, averagesRedAlone: true, luminance: frame.context.luminance(of: scene)).held
            let guide = try graph.texture(laying: refinement.guide, atAnySize: true, over: textures, in: frame) ?? scene
            return ([.plan(imaging_depth_veil(density: density).held.plan(of: distances, into: stated)), .plan(smoothing.plan(of: stated, guide: guide, into: refined))], refined)
        }
    }
}
