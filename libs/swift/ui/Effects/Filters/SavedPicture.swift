internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct SavedPicture: ComputeEffect {
    public var saves: [imaging_jpeg_copy] = [.init(quality: 75)]

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { saves.enumerated().flatMap { index, copy in copy.refusals.map { $0.within("saves[\(index)]") } } }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        switch saves.first {
        case nil: try graph.transferEffect(textures.content(), into: textures.destination, context: frame.context)
        case .some:
            let (picture, encoding) = try textures.working(.srgb, in: frame, into: &graph)
            let saved = try graph.effectTexture(like: picture, format: .rgba16Float, label: "Effects.Saved")
            try graph.encode(saves.map(\.held).plan(of: picture, holding: encoding, into: saved))
            try textures.present(saved, as: encoding, in: frame, into: &graph)
        }
    }
}
