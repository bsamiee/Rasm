internal import Containers
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct SlitScan: ComputeEffect {
    public var scan: imaging_slit_scan = .opened
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 25)

    public var drivers: EffectDriver { scan.speed > 0 ? .clock : [] }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { scan.refusals }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (picture, encoding) = try textures.working(.linear, in: frame, into: &graph)
        let scan = scan.held
        let stated = { @Sendable (step: SimulationStep, shown: any MTLTexture, stream: Pass.Plan.Stream) -> Pass.Plan in
            scan.with { scan in (scan.time, scan.interval) = (Float(step.time), Float(step.seconds)) }.plan(of: picture, into: shown, on: stream, step: step.index)
        }
        let drawn = try textures.streamed(
            Self.self, for: .init(picture.pixelFormat), like: picture, by: clock, reading: { _, _ in }, decidedBy: { step throws(RenderingError) in try stated(step, picture, Pass.Plan.Stream()).past }, in: frame,
            into: &graph, { step, shown, stream, _, _ in stated(step, shown, stream) })
        try textures.present(drawn.picture, as: encoding, in: frame, into: &graph)
    }
}
