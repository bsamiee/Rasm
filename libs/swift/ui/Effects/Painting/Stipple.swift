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
        let (light, encoding) = try textures.working(.linear, in: frame, into: &graph)
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> Read {
            Read(
                form: try graph.texture(laying: form?.holding(.data), over: textures, in: frame), stamp: try graph.texture(of: stamp?.holding(.data), over: textures, in: frame),
                moved: try graph.texture(of: motion, over: textures, in: frame))
        }
        let shown: any MTLTexture =
            switch drivers.contains(.clock) {
            case false: try drawn(placed, over: light, reading: read(in: frame, &graph), into: &graph)
            case true:
                try textures.streamed(
                    Self.self, for: (light.pixelFormat, placed.dots, placed.jitter, placed.seed), like: light, by: clock, reading: read(in:_:), in: frame, into: &graph
                ) { step, picture, stream, read, _ in
                    let read = read ?? Read(form: form.map { _ in light }, stamp: stamp.map { _ in light }, moved: light)
                    let moved = motion.map { motion in (picture: read.moved ?? light, field: motion.reading(over: light) ?? shading_motion_field()) }
                    return placed.plan(of: light, along: read.form, stamp: read.stamp, moved: moved, interval: Float(step.seconds), into: picture, on: stream, step: step.index)
                }.picture
            }
        try textures.present(shown, as: encoding, in: frame, into: &graph)
    }

    private func drawn(_ placed: imaging_stipple, over light: any MTLTexture, reading read: Read, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let picture = try graph.effectTexture(like: light, format: .rgba16Float, label: "Effects.Stippled")
        try graph.encode(placed.plan(of: light, along: read.form, stamp: read.stamp, into: picture))
        return picture
    }
}
