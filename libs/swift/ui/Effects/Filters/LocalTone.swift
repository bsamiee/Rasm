internal import Color
internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LocalTone: RenderedEffect {
    @MemberwiseInit(.public) public struct Detail: Equatable, Sendable {
        public var width: EffectLength
        public var gain: Float
    }

    @MemberwiseInit(.public) public struct Haze: Equatable, Sendable {
        @MemberwiseInit(.public) public struct Depth: Equatable, Sendable {
            public var distances: any MTLTexture
            public var density: Float
            public var refinement: GuidedFilter? = nil

            public static func == (lhs: Self, rhs: Self) -> Bool { lhs.distances === rhs.distances && (lhs.density, lhs.refinement) == (rhs.density, rhs.refinement) }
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

    private func tone(luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights) -> Local_tone {
        Local_tone(
            contrast: contrast, lift: lift, detail: SIMD2(1 - min(max(shadows, 0), 1), 1 - min(max(highlights, 0), 1)), edge: max(edge, .ulpOfOne), noise: max(noise, 0), range: range,
            haze: haze.map { haze in .init(removing: min(max(haze.strength, -1), 1), air: haze.air ?? .one, minimumTransmission: haze.minimumTransmission) } ?? .init(), luminance: luminance)
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let surround = details.map { detail in frame.points(detail.width) }.max() ?? 0
        let record = Nearby_tone(tone: tone(), radius: Float(max(surround, 0)), gain: details.first.map { detail in max(detail.gain, -1) } ?? 0)
        return EffectDraw(FilterFunction.tone, record, reach: .square(record.radius), spread: .zero, inlineFailure: haze == nil ? nil : .textureInputs)
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let side = Double(min(source.width, source.height)) * Double(frame.context.pixelLength)
        let share = { (length: EffectLength) in Float(max(frame.points(length), 0) / side) }
        let gains = details.map { detail in Detail_gain(width: max(share(detail.width), .leastNormalMagnitude), gain: max(detail.gain, -1)) }
        let tone = tone(luminance: frame.context.luminance(of: source))
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, graph throws(RenderingError) in
            let veil = try haze?.depth.flatMap { depth throws(RenderingError) in try depth.veil(over: input, in: frame, into: &graph) }
            let measures = [local_tone_role.depth: veil == nil ? haze?.depth?.distances : nil, .veil: veil?.texture].compactMapValues(\.self)
            return (veil?.passes ?? []) + [
                .plan(tone.plan(of: input, gains: gains, area: min(share(area), 1), density: haze?.depth?.density ?? 0, measuresAir: haze?.air == nil, reading: measures, into: output))
            ]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LocalTone {
    public static var clarity: Self { .clarity() }
    public static func clarity(_ gain: Float = 0.4, radius: EffectLength = 8) -> Self {
        Self(details: [.init(width: radius.scaled(by: 0.5), gain: gain), .init(width: radius, gain: 0)])
    }
}

extension LocalTone.Haze.Depth {
    fileprivate func veil(over scene: any MTLTexture, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture)? {
        try refinement.map { refinement throws(RenderingError) in
            let stated = try graph.effectTexture(like: distances, format: .r16Float, label: "Effects.Veil")
            let refined = try graph.effectTexture(like: distances, format: .r16Float, label: "Effects.Veil.Refined")
            let smoothing = refinement.filter(in: frame, averagesRedAlone: true, luminance: frame.context.luminance(of: scene))
            return (
                [.plan(Depth_veil(density: density).plan(of: distances, into: stated)), .plan(smoothing.plan(of: stated, guide: refinement.guide ?? scene, into: refined))], refined
            )
        }
    }
}
