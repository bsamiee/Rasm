internal import Color
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Stipple: ComputeEffect {
    public var drawing: imaging_stipple = .pen
    public var least: EffectLength? = nil
    public var greatest: EffectLength? = nil
    public var uniformity: EffectLength? = nil
    public var ink: Color? = nil
    public var paper: Color? = nil
    public var form: (any MTLTexture)? = nil
    public var stamp: (any MTLTexture)? = nil
    public var clock: SimulationClock? = nil

    private var colors: (ink: Color, paper: Color) {
        (ink ?? Color(light: drawing.ink, opacity: drawing.inking), paper ?? Color(light: drawing.paper, opacity: drawing.covering))
    }

    public var drivers: EffectDriver { clock == nil ? [] : .clock }
    public var authoredColors: Set<Color> { [colors.ink, colors.paper] }

    private func placed(over source: any MTLTexture, in frame: EffectFrame) -> imaging_stipple {
        let space = frame.context.working(for: source)
        let (ink, paper) = (frame.context.straight(colors.ink, in: space), frame.context.straight(colors.paper, in: space))
        var placed = drawing
        (placed.ink, placed.inking) = (.init(x: ink.x, y: ink.y, z: ink.z), ink.w)
        (placed.paper, placed.covering) = (.init(x: paper.x, y: paper.y, z: paper.z), paper.w)
        placed.luminance = .init(space.gamut.luminanceWeights)
        (placed.least_radius, placed.greatest_radius) = (frame.share(of: least) ?? drawing.least_radius, frame.share(of: greatest) ?? drawing.greatest_radius)
        placed.uniformity = frame.share(of: uniformity) ?? drawing.uniformity
        return placed
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let placed = try placed(over: textures.content(), in: frame)
        let (light, encoding) = try textures.working(.linear, in: frame, into: &graph)
        func plan(into target: any MTLTexture, on stream: Pass.Plan.Stream? = nil, step: Int? = nil) -> Pass.Plan {
            placed.plan(of: light, along: form, stamp: stamp, into: target, on: stream, step: step)
        }
        let shown: any MTLTexture
        switch clock {
        case nil:
            shown = try graph.effectTexture(like: light, format: .rgba16Float, label: "Effects.Stippled")
            try graph.encode(plan(into: shown))
        case let clock?:
            shown = try textures.streamed(Self.self, for: (light.pixelFormat, placed.dots, placed.jitter, placed.seed), like: light, by: clock, in: frame, into: &graph) { step, picture, stream, _ in
                plan(into: picture, on: stream, step: step.index)
            }.picture
        }
        try textures.present(shown, as: encoding, in: frame, into: &graph)
    }
}
