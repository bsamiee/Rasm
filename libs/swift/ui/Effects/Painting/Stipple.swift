internal import Color
internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Stipple: ComputeEffect, Equatable {
    public var dots: Int
    public var least: EffectLength = 0.5
    public var greatest: EffectLength = 3
    public var rounds: Int = 12
    public var ink: Color = .black
    public var paper: Color = .white
    public var carrying: Float = 1
    public var jitter: Float = 0.7
    public var relaxation: Float = 0.85
    public var power: Float = 1
    public var faint: Float = 0.12
    public var stretch: Float = 1
    public var uniformity: EffectLength = 5
    public var clock: SimulationClock? = nil
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { clock == nil ? [] : .clock }
    public var authoredColors: Set<Color> { [ink, paper] }

    private func record(over source: any MTLTexture, in frame: EffectFrame) -> imaging_stipple {
        let space = frame.context.destination.stored(in: source.pixelFormat).linear
        let side = Double(min(frame.bounds.width, frame.bounds.height))
        func light(_ color: Color) -> (color: SIMD3<Float>, opacity: Float) {
            let light = EffectContext.convertLinearDisplayP3(frame.context.resolveRGBA(color), to: space)
            return (SIMD3(light.x, light.y, light.z), light.w)
        }
        let (dot, ground) = (light(ink), light(paper))
        func share(_ length: EffectLength) -> Float { Float(min(max(frame.points(length) / side, 0), 1)) }
        return imaging_stipple(
            ink: .init(dot.color), inking: dot.opacity, paper: .init(ground.color), covering: ground.opacity, luminance: .init(space.gamut.luminanceWeights), dots: UInt32(clamping: dots), rounds: UInt32(clamping: rounds), least_radius: share(least),
            greatest_radius: share(greatest), carrying: carrying, jitter: jitter, relaxation: relaxation, power: power, faint: faint, stretch: stretch, uniformity: share(uniformity), seed: seed)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let record = record(over: try textures.content(), in: frame)
        let (light, encoding) = try textures.working(.linear, in: frame, into: &graph)
        switch clock {
        case nil:
            let shown = try graph.effectTexture(like: light, format: .rgba16Float, label: "Effects.Stippled")
            try graph.encode(record.plan(of: light, into: shown))
            try textures.present(shown, as: encoding, in: frame, into: &graph)
        case let clock?:
            func plan(of step: SimulationStep, on pictures: StreamedPictures) -> Pass.Plan {
                record.plan(of: light, into: step.states(in: pictures.shown).after, on: pictures.stream, step: step.index)
            }
            let (pictures, last, share) = try textures.session.evolve(
                Self.self, for: (light.pixelFormat, dots, jitter, seed), over: [light.width, light.height], clock: clock, to: frame.context.time, into: &graph,
                make: { allocator throws(RenderingError) in try StreamedPictures(like: light, by: allocator) { step, pictures in plan(of: step, on: pictures) } },
                step: { pictures, step, graph throws(RenderingError) in _ = try graph.encode(plan(of: step, on: pictures)) })
            try textures.present(pictures.picture(at: last, share: share), as: encoding, in: frame, into: &graph)
        }
    }
}
