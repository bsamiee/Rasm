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

    private struct Asked: Hashable, Sendable {
        let edit: ClipEdit
        let reading: Reading
        let time: Duration
    }

    @Init(label: "_") public var edit: ClipEdit
    public var fit: picture_fit = .covering

    public init(_ clip: ClipDecoder, fit: picture_fit = .covering) { self.init(ClipEdit(clip), fit: fit) }

    public var drivers: EffectDriver { .clock }

    // --- [READING]

    private func shot(_ reading: Reading, at time: Duration, in session: ComputeEffectSession, _ graph: borrowing PassGraph) throws(RenderingError) -> ClipEdit.Shot? {
        let asked: ClipEdit.Reading = reading == .motion ? .motion : .light
        switch SubmissionWaits.current {
        case let submission?:
            return try submission.value(for: Asked(edit: edit, reading: reading, time: time)) { [edit] () async throws(RenderingError) in
                try await edit.shot(asked, at: time).map { shot in [shot] } ?? []
            }.first
        case nil:
            let player = try session.resources(of: ClipPlayer.self, for: edit, in: graph) { _ in ClipPlayer(edit) }
            let played = try player.shot(asked, at: time)
            switch played?.isExact {
            case false?: session.requestFrame()
            case true?, nil: ()
            }
            return played?.shot
        }
    }

    public func field(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let shot = try shot(reading, at: .seconds(frame.context.time), in: textures.session.shared.instance(self), graph)
        func field(_ texture: any MTLTexture, lanes: Range<Int> = 0..<4, scale: Float = 1) -> Field {
            .picture(.texture(texture), fit: fit, across: .transparentBlack, down: .transparentBlack, scale: scale, lanes: lanes)
        }
        return switch (reading, shot.map { shot in (texture: shot.picture.texture, pace: shot.pace) }) {
        case (.picture, let (texture, _)?): field(texture)
        case (.motion, let (texture, pace)?):
            field(texture, lanes: 0..<2, scale: Float(pace) / Float(min(texture.width, texture.height)))
                .combined(.product, with: field(texture, lanes: 2..<3).combined(.greatest, with: .value(0)))
        case (.picture, nil), (.motion, nil): .value(0)
        }
    }
}
