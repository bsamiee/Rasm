internal import Color
internal import Encoding
internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct GuidedFilter: RenderedEffect {
    public var radius: EffectLength = 3
    public var tolerance: Float = 0.14
    public var guide: FieldPicture? = nil
    public var reduction: Int = 0
    public var color: Float = 1
    public var black: Float = 0

    public var drivers: EffectDriver { guide?.drivers ?? [] }

    internal func filter(in frame: EffectFrame, averagesRedAlone isScalar: Bool = false, luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights) -> imaging_guided_filter {
        imaging_guided_filter(
            radius: Int((frame.points(radius) / Double(frame.context.pixelLength)).rounded()), tolerance: tolerance, reduction: reduction, color: color, black: black, averagesRedAlone: isScalar,
            luminance: luminance)
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let filter = filter(in: frame)
        let record = imaging_guided(guide: filter.guide, tolerance: filter.tolerance * filter.tolerance, radius: Float(frame.points(radius)))
        return EffectDraw(record, reach: .square(record.held.radius), spread: .zero, dithers: true, refusal: guide == nil ? nil : .textureInputs)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let guide = try graph.texture(laying: guide, atAnySize: true, over: textures, in: frame)
        let filter = filter(in: frame, luminance: frame.context.luminance(of: source)).held
        switch frame.points(radius) {
        case ...0: try EffectDraw.unchanged.encode(textures, in: frame, into: &graph)
        default:
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, _ throws(RenderingError) in [.plan(filter.plan(of: input, guide: guide, into: output))]
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EffectContext { internal func luminance(of picture: any MTLTexture) -> SIMD3<Float> { destination.stored(in: picture.pixelFormat).linear.gamut.luminanceWeights } }
