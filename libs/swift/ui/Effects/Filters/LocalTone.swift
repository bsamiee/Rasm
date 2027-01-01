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

    private var inputs: [FieldPicture] { haze?.depth.map { depth in [depth.distances] + (depth.refinement?.inputs ?? []) } ?? [] }
    public var drivers: EffectDriver { inputs.drivers }
    public var authoredColors: [EffectColor] { inputs.authoredColors }

    private func tone(luminance: SIMD3<Float>) -> imaging_local_tone {
        imaging_local_tone(
            contrast: contrast, lift: lift, detail: 1 - SIMD2(shadows, highlights), edge: edge, noise: noise, range: range,
            haze: haze.map { haze in .init(removing: haze.strength, air: haze.air ?? .one, minimumTransmission: haze.minimumTransmission) } ?? .init(), luminance: luminance)
    }

    private func widths(over size: CGSize, in frame: EffectFrame) -> (values: [Double], error: RenderingError?) {
        let side = Double(min(size.width, size.height))
        let widths = details.map { detail in frame.points(detail.width) / side }
        let astray = widths.indices.first { index in
            let width = widths[index]
            return !width.isFinite || width <= 0 || (index > 0 && width < widths[index - 1])
        }
        return (widths, astray.map { index in .refused(.init(.unfit, at: "details[\(index)].width", value: widths[index], stating: "Widths of details are above 0 and grow from one to the next")) })
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let unfit = widths(over: frame.bounds.size, in: frame).error
        let surround = details.last.map { detail in frame.points(detail.width) } ?? 0
        let side = frame.shortSide
        let record = imaging_nearby_tone(tone: tone(luminance: frame.context.luminance), radius: Float(surround), gain: details.first?.gain ?? 0)
        return EffectDraw(
            record, reach: .square(record.held.radius), spread: .zero, dithers: true, refusal: unfit ?? (haze == nil ? nil : .textureInputs),
            refusals: unsafe imaging_tone_by_area.refusals(of: frame.points(area) / side, at: \.area))
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let size = frame.size(of: source)
        let widths = widths(over: size, in: frame)
        try widths.error?.raise()
        let gains = zip(widths.values, details).map { width, detail in imaging_detail_gain(width: Float(width), gain: detail.gain).held }
        let spread = Float(frame.points(area) / Double(min(size.width, size.height)))
        let tone = tone(luminance: frame.context.luminance(of: source)).held
        try textures.filter(in: frame, into: &graph) { input, output, graph throws(RenderingError) in
            let distances = try graph.texture(laying: haze?.depth?.distances.holding(.data), over: textures, in: frame)
            let veil = try distances.flatMap { distances throws(RenderingError) in try haze?.depth?.veil(from: distances, over: input, of: textures, in: frame, into: &graph) }
            let measures = [imaging_local_tone_role.depth: veil == nil ? distances : nil, .veil: veil?.texture].compactMapValues(\.self)
            return (veil?.passes ?? []) + [
                .plan(
                    tone.plan(
                        of: input, gains: gains, area: unsafe imaging_tone_by_area.held(spread, at: \.area), density: haze?.depth?.density ?? 0, measuresAir: haze?.air == nil, reading: measures,
                        into: output))
            ]
        }
    }
}

extension LocalTone.Haze.Depth {
    fileprivate func veil(
        from distances: any MTLTexture, over scene: any MTLTexture, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture)? {
        let smoothing = try refinement.flatMap { refinement throws(RenderingError) in try refinement.filter(in: frame, averagesRedAlone: true, luminance: frame.context.luminance(of: scene))?.held }
        return try smoothing.map { smoothing throws(RenderingError) in
            let stated = try graph.effectTexture(like: distances, format: .r16Float, label: "Effects.Veil")
            let refined = try graph.effectTexture(like: distances, format: .r16Float, label: "Effects.Veil.Refined")
            let measures = try refinement?.measures(over: textures, in: frame, into: &graph)
            return (
                [
                    .plan(imaging_depth_veil(density: density).held.plan(of: distances, into: stated)),
                    .plan(smoothing.plan(of: stated, guide: measures?.guide ?? scene, weights: measures?.weights, into: refined))
                ], refined
            )
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == LocalTone {
    public static func clarity(_ gain: Float = 0.4, radius: EffectLength = 8) -> Self { Self(details: [.init(width: radius.scaled(by: 0.5), gain: gain), .init(width: radius, gain: 0)]) }
}
