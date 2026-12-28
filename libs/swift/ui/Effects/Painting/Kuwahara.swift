internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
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
    public var drivers: EffectDriver { [regions, form].compactMap(\.self).drivers }

    private func placed(in frame: EffectFrame, share: Double = 1) -> imaging_kuwahara {
        var placed = brush
        (placed.radius, placed.uniformity) = (Float(share) * (frame.share(of: radius) ?? brush.radius), frame.share(of: uniformity) ?? brush.uniformity)
        return placed
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let placed = placed(in: frame)
        let brush = placed.held
        let side = Float(min(frame.bounds.width, frame.bounds.height))
        let tensor = Float(frame.context.pixelLength) + Float(3).squareRoot() * side * brush.uniformity
        let stretch = max(1 + brush.eccentricity, 1 / (1 + brush.eccentricity))
        let isWhole = brush.hold == 0 && regions == nil && form == nil
        return EffectDraw(placed, reach: .square(max(side * brush.radius * stretch, tensor)), spread: .zero, dithers: true, refusal: isWhole ? nil : .textureInputs)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let share = try textures.share(in: frame, into: &graph)
        let brush = placed(in: frame, share: share.value).held
        let regions = try graph.texture(laying: regions?.holding(.data), sampling: .nearest, over: textures, in: frame)
        let form = try graph.texture(laying: form?.holding(.data), over: textures, in: frame)
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(brush.plan(of: input, radii: share.picture, regions: regions, along: form, into: output))]
        }
    }
}
