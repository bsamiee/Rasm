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
    public var weights: FieldPicture? = nil
    public var reduction: Int = 0
    public var color: Float = 1
    public var black: Float = 0

    var inputs: [FieldPicture] { [guide, weights].compactMap(\.self) }
    public var drivers: EffectDriver { inputs.drivers }
    public var authoredColors: [EffectColor] { inputs.authoredColors }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        switch Result(catching: { () throws(RenderingError) in try filter(in: frame, luminance: frame.context.luminance) }) {
        case .success(nil): return .unchanged
        case .failure(let error): return EffectDraw.unchanged.refused(by: error)
        case .success(let filter?):
            let record = imaging_guided(guide: filter.guide, tolerance: filter.tolerance * filter.tolerance, radius: Float(frame.points(radius)))
            return EffectDraw(record, reach: .square(record.held.radius), spread: .zero, dithers: true, refusal: inputs.isEmpty ? nil : .textureInputs)
        }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        switch try filter(in: frame, luminance: frame.context.luminance(of: source))?.held {
        case nil: try graph.transferEffect(source, into: textures.destination, context: frame.context)
        case let filter?:
            let (guide, weights) = try measures(over: textures, in: frame, into: &graph)
            try textures.filter(in: frame, into: &graph) { input, output, _ throws(RenderingError) in [.plan(filter.plan(of: input, guide: guide, weights: weights, into: output))] }
        }
    }

    func measures(over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> (guide: (any MTLTexture)?, weights: (any MTLTexture)?) {
        (try graph.texture(laying: guide, atAnySize: true, over: textures, in: frame), try graph.texture(laying: weights?.holding(.data), atAnySize: true, over: textures, in: frame))
    }

    func filter(in frame: EffectFrame, averagesRedAlone isScalar: Bool = false, luminance: SIMD3<Float>) throws(RenderingError) -> imaging_guided_filter? {
        let texels = frame.pixels(radius)
        try RenderingError.require(texels.isFinite, .invalid, at: "radius", stating: "A guided filter needs a finite radius in texels")
        switch texels {
        case ...0: return nil
        default:
            let width = max(texels.rounded(), 1)
            try RenderingError.require(none: imaging_guided_filter.refusals(of: width, at: \.radius) + imaging_guided_filter.refusals(of: Double(reduction), at: \.reduction))
            return imaging_guided_filter(radius: Int(width), tolerance: tolerance, reduction: reduction, color: color, black: black, averagesRedAlone: isScalar, luminance: luminance)
        }
    }
}
