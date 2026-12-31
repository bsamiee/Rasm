internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
public import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Kuwahara: RenderedEffect, LayerEffect {
    public var brush: imaging_kuwahara = .anisotropic
    public var radius: EffectLength? = nil
    public var uniformity: EffectLength? = nil
    public var regions: FieldPicture? = nil
    public var form: FieldPicture? = nil

    public var appliesLimit: Bool { true }
    private var inputs: [FieldPicture] { [regions, form].compactMap(\.self) }
    public var drivers: EffectDriver { inputs.drivers }
    public var authoredColors: [EffectColor] { inputs.authoredColors }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let placed = placed(in: frame)
        let brush = placed.held
        let side = Float(min(frame.bounds.width, frame.bounds.height))
        let tensor = Float(frame.pixelSpan) + Float(3).squareRoot() * side * brush.uniformity
        let stretch = max(1 + brush.eccentricity, 1 / (1 + brush.eccentricity))
        let isWhole = brush.hold == 0 && regions == nil && form == nil
        return EffectDraw(placed, reach: .square(max(side * brush.radius * stretch, tensor)), spread: .zero, dithers: true, refusal: isWhole ? nil : .textureInputs)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.drawing(in: frame, into: &graph) { share, textures, frame, graph throws(RenderingError) in
            let brush = placed(in: frame, share: share.value).held
            let regions = try graph.texture(laying: regions?.holding(.data), sampling: .nearest, over: textures, in: frame)
            let form = try graph.texture(laying: form?.holding(.data), over: textures, in: frame)
            try textures.filter(in: frame, into: &graph) { input, output, _ throws(RenderingError) in
                [.plan(try brush.plan(of: input, radii: share.picture, regions: regions, along: form, into: output))]
            }
        }
    }

    private func placed(in frame: EffectFrame, share: Double = 1) -> imaging_kuwahara {
        var placed = brush
        (placed.radius, placed.uniformity) = (Float(share) * (frame.share(of: radius) ?? brush.radius), frame.share(of: uniformity) ?? brush.uniformity)
        return placed
    }
}
