internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Kuwahara: RenderedEffect {
    public var radius: EffectLength = .share(14.0 / 1080)
    public var sharpness: Float = 8
    public var eccentricity: Float = 1
    public var uniformity: EffectLength = .share(10.0 / 3240)
    public var hold: Float = 0
    public var changes: ClosedRange<Float> = 0.015...0.15

    public var appliesLimit: Bool { true }

    private func brush(in frame: EffectFrame, share: Double = 1) -> imaging_kuwahara {
        let side = Double(max(1, min(frame.bounds.width, frame.bounds.height)))
        let measure = { (length: EffectLength) in Float(min(max(frame.points(length) / side, 0), 1)) }
        return imaging_kuwahara(
            radius: Float(share) * measure(radius), sharpness: min(max(sharpness, 0), 64), eccentricity: min(max(eccentricity, -0.9), 4), uniformity: measure(uniformity),
            hold: min(max(hold, 0), 1), across: changes)
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let brush = brush(in: frame)
        let side = Float(min(frame.bounds.width, frame.bounds.height))
        let tensor = Float(frame.context.pixelLength) + Float(3).squareRoot() * side * brush.uniformity
        let stretch = 1 + max(brush.eccentricity, 0)
        let across = 1 / (1 + min(brush.eccentricity, 0))
        return EffectDraw(
            FilterFunction.kuwahara, brush, reach: .square(max(side * brush.radius * max(stretch, across), tensor)), spread: .zero, inlineFailure: brush.hold > 0 ? .textureInputs : nil)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let share = try textures.share(in: frame, into: &graph)
        let brush = brush(in: frame, share: share.value)
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(brush.plan(of: input, radii: share.picture, into: output))]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Kuwahara {
    public static var kuwahara: Self { Self() }
    public static func kuwahara(radius: EffectLength) -> Self { Self(radius: radius) }
}
