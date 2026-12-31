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

@DefaultedCodable @MemberwiseInit(.public) public struct Stipple: ComputeEffect, LayerEffect, Simulated {
    private struct Read {
        let form: (any MTLTexture)?
        let stamp: (any MTLTexture)?
        let moved: (any MTLTexture)?
    }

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

    public var drivers: EffectDriver {
        let clock: EffectDriver = settles || motion != nil ? .clock : []
        let read: EffectDriver = [form, stamp].compactMap(\.self).drivers
        return read.union(clock).union(motion?.drivers ?? [])
    }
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
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> Read {
            Read(
                form: try graph.texture(laying: form?.holding(.data), over: textures, in: frame), stamp: try graph.texture(of: stamp?.holding(.data), over: textures, in: frame),
                moved: try graph.texture(of: motion, over: textures, in: frame))
        }
        try textures.filter(in: frame, into: &graph) { input, output, graph throws(RenderingError) in
            let key = ComputeEffectSession.Identity(input.pixelFormat, placed.dots, placed.jitter, placed.seed)
            let standing = Read(form: form.map { _ in input }, stamp: stamp.map { _ in input }, moved: input)
            let settling = drivers.contains(.clock) ? clock : nil
            return try textures.passes(Self.self, for: key, of: input, into: output, by: settling, reading: read(in:_:), in: frame, into: &graph) { step, given, picture, stream throws(RenderingError) in
                let given = given ?? standing
                let moved = motion.map { motion in (picture: given.moved ?? input, field: motion.reading(over: input) ?? shading_motion_field()) }
                return placed.plan(
                    of: input, along: given.form, stamp: given.stamp, moved: moved, interval: Float(step.seconds), into: picture, on: stream, step: stream.map { _ in step.index })
            }
        }
    }
}
