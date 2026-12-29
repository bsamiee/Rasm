internal import Encoding
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct PoseHold: ComputeEffect {
    public var poses: [imaging_pose]
    public var objects: FieldPicture
    public var camera: PictureMotion? = nil
    public var plate: FieldPicture? = nil
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 24)

    public var drivers: EffectDriver { [objects, plate].compactMap(\.self).drivers.union(camera?.drivers ?? []).union(.clock) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try poses.allSatisfy { $0.frames == 1 } ? graph.transferEffect(textures.content(), into: textures.destination, context: frame.context) : held(textures, in: frame, into: &graph)
    }

    private func held(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (picture, encoding) = try textures.working(.linear, in: frame, into: &graph)
        let field = camera?.reading(over: picture) ?? shading_motion_field()
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> [imaging_pose_role: any MTLTexture] {
            let sources: [imaging_pose_role: FieldPicture?] = [.objects: objects, .plate: plate]
            var given = try graph.textures(of: sources, over: textures, in: frame) { role -> PictureUse in role == .objects ? .labels : .picture(encoding) }
            given[.camera] = try graph.texture(of: camera, over: textures, in: frame)
            return given
        }
        let standing = [imaging_pose_role.camera: camera.map { _ in picture }, .plate: plate.map { _ in picture }].compactMapValues(\.self)
        let stated = { @Sendable (step: SimulationStep, shown: any MTLTexture, stream: Pass.Plan.Stream, given: [imaging_pose_role: any MTLTexture]) -> Pass.Plan in
            poses.plan(
                of: picture, objects: given[.objects] ?? picture, camera: given[.camera], field: field, plate: given[.plate], into: shown, on: stream, step: step.index, interval: Float(step.seconds))
        }
        let drawn = try textures.streamed(
            Self.self, for: .init(picture.pixelFormat, poses.map { [$0.object, $0.frames] }), like: picture, by: clock, reading: read(in:_:),
            decidedBy: { step in try? stated(step, picture, Pass.Plan.Stream(), standing).past }, in: frame, into: &graph,
            { step, shown, stream, given, _ in stated(step, shown, stream, given ?? standing) })
        try textures.present(drawn.picture, as: encoding, in: frame, into: &graph)
    }
}
