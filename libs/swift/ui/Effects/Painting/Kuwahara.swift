public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Kuwahara: RenderedEffect {
    public var brush: imaging_kuwahara = .anisotropic
    public var radius: EffectLength? = nil
    public var uniformity: EffectLength? = nil
    public var regions: (any MTLTexture)? = nil
    public var form: (any MTLTexture)? = nil

    public var appliesLimit: Bool { true }

    public static func == (left: Self, right: Self) -> Bool {
        identical(left.brush, right.brush) && (left.radius, left.uniformity) == (right.radius, right.uniformity) && left.regions === right.regions && left.form === right.form
    }

    private func placed(in frame: EffectFrame, share: Double = 1) -> imaging_kuwahara {
        var placed = brush
        (placed.radius, placed.uniformity) = (Float(share) * (frame.share(of: radius) ?? brush.radius), frame.share(of: uniformity) ?? brush.uniformity)
        return placed
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let brush = placed(in: frame)
        let side = Float(min(frame.bounds.width, frame.bounds.height))
        let tensor = Float(frame.context.pixelLength) + Float(3).squareRoot() * side * brush.uniformity
        let stretch = max(1 + max(brush.eccentricity, 0), 1 / (1 + min(brush.eccentricity, 0)))
        let isWhole = brush.hold == 0 && regions == nil && form == nil
        return EffectDraw(FilterFunction.kuwahara, brush, reach: .square(max(side * brush.radius * stretch, tensor)), spread: .zero, inlineFailure: isWhole ? nil : .textureInputs)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let share = try textures.share(in: frame, into: &graph)
        let brush = placed(in: frame, share: share.value)
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(brush.plan(of: input, radii: share.picture, regions: regions, along: form, into: output))]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Kuwahara {
    public static var kuwahara: Self { Self() }
    public static func kuwahara(radius: EffectLength) -> Self { Self(radius: radius) }
}
