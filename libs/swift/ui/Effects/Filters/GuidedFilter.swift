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
    public var authoredColors: [EffectColor] { guide?.authoredColors ?? [] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        switch Result(catching: { () throws(RenderingError) in try filter(in: frame, luminance: frame.context.luminance) }) {
        case .success(nil): return .unchanged
        case .failure(let error): return EffectDraw.unchanged.refused(by: error)
        case .success(let filter?):
            let record = imaging_guided(guide: filter.guide, tolerance: filter.tolerance * filter.tolerance, radius: Float(frame.points(radius)))
            return EffectDraw(record, reach: .square(record.held.radius), spread: .zero, dithers: true, refusal: guide == nil ? nil : .textureInputs)
        }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        switch try filter(in: frame, luminance: frame.context.luminance(of: source))?.held {
        case nil: try graph.transferEffect(source, into: textures.destination, context: frame.context)
        case let filter?:
            let guide = try graph.texture(laying: guide, atAnySize: true, over: textures, in: frame)
            try textures.filter(in: frame, into: &graph) { input, output, _ throws(RenderingError) in [.plan(filter.plan(of: input, guide: guide, into: output))] }
        }
    }

    func filter(in frame: EffectFrame, averagesRedAlone isScalar: Bool = false, luminance: SIMD3<Float>) throws(RenderingError) -> imaging_guided_filter? {
        let texels = frame.pixels(radius)
        try RenderingError.require(texels.isFinite, .invalid, at: "radius", stating: "A guided filter needs a finite radius in texels")
        func whole(_ number: Double, _ least: Double, at place: String) throws(RenderingError) -> Int {
            let most = 0x1p14
            try RenderingError.require((least...most).contains(number), .refused(.init(number, outside: least...most, at: place, titled: "The \(place) of a guided filter in texels")))
            return Int(number)
        }
        return try texels <= 0
            ? nil
            : imaging_guided_filter(
                radius: whole(max(texels.rounded(), 1), 1, at: "radius"), tolerance: tolerance, reduction: whole(Double(reduction), 0, at: "reduction"), color: color, black: black,
                averagesRedAlone: isScalar, luminance: luminance)
    }
}
