public import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorMatch: ComputeEffect {
    public var drivers: EffectDriver {
        let shares: [FieldPicture?] = regions.flatMap { region in [region.matte, region.table] }
        let references: [FieldPicture?] = regions.flatMap(\.references).flatMap { reference in [reference.picture, reference.matte] }
        return [shares, references, [kept]].joined().compactMap(\.self).drivers
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { regions.flatMap { region in region.change.refusals + region.anchors.refusals } }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let scene = try textures.content()
        try textures.lit(in: shading_color_encoding(), of: frame, label: "Effects.ColorMatch", into: &graph) { light, picture, graph throws(RenderingError) in
            func held(_ stated: FieldPicture?) throws(RenderingError) -> FieldPicture? { try graph.texture(of: stated, over: textures, in: frame).map { held in .texture(held) } }
            func laid(_ share: FieldPicture?) throws(RenderingError) -> FieldPicture? {
                try graph.texture(laying: share?.holding(.data), over: textures, in: frame).map { share in .texture(share) }
            }
            var match = self
            match.kept = try laid(kept)
            match.regions = try regions.map { region throws(RenderingError) in
                var region = region
                (region.change, region.matte, region.table) = (region.change.held, try laid(region.matte), try held(region.table))
                region.references = try region.references.map { reference throws(RenderingError) in
                    Reference(picture: try held(reference.picture) ?? reference.picture, matte: try held(reference.matte?.holding(.data)))
                }
                return region
            }
            try graph.encode(match.plan(of: light ?? scene, into: picture))
        }
    }
}
