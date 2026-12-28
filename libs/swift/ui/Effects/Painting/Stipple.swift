internal import Color
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Stipple: ComputeEffect, Simulated {
    public var drawing: imaging_stipple = .pen
    public var least: EffectLength? = nil
    public var greatest: EffectLength? = nil
    public var uniformity: EffectLength? = nil
    public var ink: EffectColor? = nil
    public var paper: EffectColor? = nil
    public var form: FieldPicture? = nil
    public var stamp: FieldPicture? = nil
    public var motion: PictureMotion? = nil
    public var settles: Bool = false
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 24)

    private var colors: (ink: EffectColor, paper: EffectColor) { (ink ?? .light(drawing.ink, opacity: drawing.inking), paper ?? .light(drawing.paper, opacity: drawing.covering)) }

    public var drivers: EffectDriver { settles || motion != nil ? .clock : [] }
    public var authoredColors: [EffectColor] { [colors.ink, colors.paper] }

    private func placed(in frame: EffectFrame, over space: PixelColorSpace = .extendedLinearSRGB) -> imaging_stipple {
        let (ink, paper) = (frame.context.straight(colors.ink, in: space), frame.context.straight(colors.paper, in: space))
        var placed = drawing
        (placed.ink, placed.inking) = (.init(x: ink.x, y: ink.y, z: ink.z), ink.w)
        (placed.paper, placed.covering) = (.init(x: paper.x, y: paper.y, z: paper.z), paper.w)
        placed.luminance = .init(space.gamut.luminanceWeights)
        (placed.least_radius, placed.greatest_radius) = (frame.share(of: least) ?? drawing.least_radius, frame.share(of: greatest) ?? drawing.greatest_radius)
        placed.uniformity = frame.share(of: uniformity) ?? drawing.uniformity
        return placed
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { placed(in: frame).refusals }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let placed = try placed(in: frame, over: frame.context.working(for: textures.content())).held
        let (light, encoding) = try textures.working(.linear, in: frame, into: &graph)
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> (form: (any MTLTexture)?, stamp: (any MTLTexture)?, moved: (any MTLTexture)?) {
            (
                try graph.texture(laying: form?.holding(.data), over: textures, in: frame), try graph.texture(of: stamp?.holding(.data), over: textures, in: frame),
                try graph.texture(of: motion, over: textures, in: frame)
            )
        }
        let shown: any MTLTexture
        switch drivers.contains(.clock) {
        case false:
            let held = try read(in: frame, &graph)
            shown = try graph.effectTexture(like: light, format: .rgba16Float, label: "Effects.Stippled")
            try graph.encode(placed.plan(of: light, along: held.form, stamp: held.stamp, into: shown))
        case true:
            shown = try textures.streamed(
                Self.self, for: (light.pixelFormat, placed.dots, placed.jitter, placed.seed), like: light, by: clock, reading: read(in:_:), in: frame, into: &graph
            ) { step, picture, stream, read, _ in
                let moved = motion.map { motion in (picture: read?.moved ?? light, field: motion.reading(over: light) ?? motion_field()) }
                return placed.plan(of: light, along: read?.form ?? form.map { _ in light }, stamp: read?.stamp ?? stamp.map { _ in light }, moved: moved, interval: Float(step.seconds), into: picture, on: stream, step: step.index)
            }.picture
        }
        try textures.present(shown, as: encoding, in: frame, into: &graph)
    }
}
