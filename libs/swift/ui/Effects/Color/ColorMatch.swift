public import Imaging
public import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorMatch: ComputeEffect {
    private var inputs: [FieldPicture] {
        let pictures: [FieldPicture?] = regions.flatMap { region in [region.matte, region.table] + region.references.flatMap { reference in [reference.picture, reference.matte] } }
        return (pictures + [kept]).compactMap(\.self)
    }

    public var drivers: EffectDriver { inputs.drivers }
    public var authoredColors: [EffectColor] { inputs.authoredColors }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] {
        let rows = regions.enumerated().flatMap { index, region in
            let anchors = region.anchors.enumerated().flatMap { place, anchor in anchor.refusals.map { refusal in refusal.within("anchors[\(place)]") } }
            return (region.change.refusals.map { refusal in refusal.within("change") } + anchors).map { refusal in refusal.within("regions[\(index)]") }
        }
        return fit.refusals.map { refusal in refusal.within("fit") } + rows
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try requireRegions()
        let scene = try textures.content()
        try textures.lit(in: shading_color_encoding(), of: frame, label: "Effects.ColorMatch", into: &graph) { light, picture, graph throws(RenderingError) in
            func held(_ stated: FieldPicture?) throws(RenderingError) -> FieldPicture? { try graph.texture(of: stated, over: textures, in: frame).map { held in .texture(held) } }
            func laid(_ share: FieldPicture?) throws(RenderingError) -> FieldPicture? { try graph.texture(laying: share?.holding(.data), over: textures, in: frame).map { share in .texture(share) } }
            var match = self
            match.kept = try laid(kept)
            match.regions = try regions.map { region throws(RenderingError) in
                var region = region
                (region.change, region.matte, region.table) = (region.change.held, try laid(region.matte), try held(region.table?.holding(.data)))
                region.references = try region.references.map { reference throws(RenderingError) in
                    Reference(picture: .texture(try graph.opened(reference.picture, over: textures, in: frame)), matte: try held(reference.matte?.holding(.data)))
                }
                return region
            }
            try graph.encode(match.plan(of: light ?? scene, into: picture))
        }
    }
}
