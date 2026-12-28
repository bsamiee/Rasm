internal import Color
internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GuidedFilter: RenderedEffect {
    public var radius: EffectLength = 3
    public var tolerance: Float = 0.14
    public var guide: (any MTLTexture)? = nil
    public var reduction: Int = 0
    public var color: Float = 1
    public var black: Float = 0

    public static func == (lhs: Self, rhs: Self) -> Bool {
        (lhs.radius, lhs.tolerance, lhs.reduction, lhs.color, lhs.black) == (rhs.radius, rhs.tolerance, rhs.reduction, rhs.color, rhs.black) && lhs.guide === rhs.guide
    }

    internal func filter(in frame: EffectFrame, averagesRedAlone isScalar: Bool = false, luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights) -> imaging_guided_filter {
        imaging_guided_filter(
            radius: max(1, Int((frame.points(radius) / Double(frame.context.pixelLength)).rounded())), tolerance: max(0.02, tolerance), reduction: max(0, reduction), color: max(color, 0),
            black: max(black, 0), averagesRedAlone: isScalar, luminance: luminance)
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let filter = filter(in: frame)
        let record = Imaging_guided(guide: filter.guide, tolerance: filter.tolerance * filter.tolerance, radius: Float(max(frame.points(radius), 0)))
        return EffectDraw(FilterFunction.guided, record, reach: .square(record.radius), spread: .zero, inlineFailure: guide == nil ? nil : .textureInputs)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let guide = guide ?? textures.picture
        let filter = filter(in: frame, luminance: frame.context.luminance(of: source))
        switch frame.points(radius) {
        case ...0: try EffectDraw.unchanged.encode(source: source, destination: textures.destination, in: frame, into: &graph)
        default:
            try EffectLibrary.filter(Self.self, source: source, image: guide, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, _ throws(RenderingError) in [.plan(filter.plan(of: input, guide: guide, into: output))]
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == GuidedFilter {
    public static var guidedFilter: Self { Self() }
    public static func guidedFilter(radius: EffectLength, tolerance: Float = 0.14) -> Self { Self(radius: radius, tolerance: tolerance) }
}

extension EffectContext {
    internal func luminance(of picture: any MTLTexture) -> SIMD3<Float> { destination.stored(in: picture.pixelFormat).linear.gamut.luminanceWeights }
}
