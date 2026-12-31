public import Containers
internal import Encoding
public import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct ClipSource: FieldSource, Editable {
    public enum Reading: String, Codable, Hashable, Sendable {
        case picture
        case motion
    }

    @Init(label: "_") public var edit: ClipEdit
    public var fit: shading_picture_fit = .covering

    public init(_ clip: ClipDecoder, fit: shading_picture_fit = .covering) { self.init(ClipEdit(clip), fit: fit) }

    public var drivers: EffectDriver { .clock }

    // --- [READING]

    private func shot(_ reading: Reading, in frame: EffectFrame, by session: ComputeEffectSession, _ graph: borrowing PassGraph) throws(RenderingError) -> ClipEdit.Shot? {
        let (asked, time, eye): (ClipEdit.Reading, Duration, ImageFrame.Eye?) = (reading == .motion ? .motion : .light, .seconds(frame.context.time), frame.context.eye)
        switch SubmissionWaits.current {
        case let submission?:
            return try edit.source(of: asked, at: time, eye: eye).map { source throws(RenderingError) -> ClipEdit.Shot in
                try submission.value(for: source) { () async throws(RenderingError) in try await source.shot() }
            }
        case nil:
            let player = try session.resources(of: ClipPlayer.self, for: .init(edit), in: graph) { _ in ClipPlayer(edit) }
            let played = try player.shot(asked, at: time, eye: eye)
            session.requestFrame(while: !played.isExact)
            return played.shot
        }
    }

    public func field(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let shot = try shot(reading, in: frame, by: textures.session.shared.instance(self), graph)
        func field(_ texture: any MTLTexture, lanes: Range<Int> = 0..<4, scale: Float = 1) -> Field {
            .picture(.texture(texture), fit: fit, across: .transparent_black, down: .transparent_black, scale: scale, lanes: lanes)
        }
        func motion(_ texture: any MTLTexture, over pace: Float) -> Field {
            let sure = field(texture, lanes: 2..<3).combined(.greatest, with: .value(0))
            return field(texture, lanes: 0..<2, scale: pace / Float(texture.extent.min())).combined(.product, with: sure)
        }
        return switch (reading, shot) {
        case (.picture, let shot?): field(shot.picture.texture)
        case (.motion, let shot?): motion(shot.picture.texture, over: Float(shot.pace))
        case (.picture, nil), (.motion, nil): .value(0)
        }
    }
}
