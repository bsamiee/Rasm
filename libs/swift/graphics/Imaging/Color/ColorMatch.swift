internal import Encoding
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct ColorMatch: Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct Reference: Sendable {
        public var picture: FieldPicture
        public var matte: FieldPicture? = nil
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Region: Sendable {
        public var references: [Reference]
        public var change: imaging_color_match = .standard
        public var anchors: [imaging_color_move] = []
        public var matte: FieldPicture? = nil
        public var table: FieldPicture? = nil
    }

    public var regions: [Region]
    public var fit: imaging_match_fit = .standard
    public var kept: FieldPicture? = nil

    public func plan(of scene: any MTLTexture, version: UInt64? = nil, returningTables: Bool = false, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        try requireRegions()
        let references = regions.flatMap(\.references)
        let guides: [[imaging_match_role: FieldPicture?]] = try [
            [.kept: kept], imaging_match_role.mattes.numbering(regions.map(\.matte)), imaging_match_role.changes.numbering(regions.map(\.table)),
            imaging_match_role.reference_mattes.numbering(references.map(\.matte))
        ]
        let shown = try imaging_match_role.references.numbering(references.map(\.picture))
        let pictures = guides.reduce(shown) { bound, guide in bound.merging(guide.compactMapValues { picture in picture?.holding(.data) }) { own, _ in own } }
        let textures = try pictures.mapValues { picture throws(RenderingError) in try picture.texture(on: scene.device) }
        let reading = textures.merging([.scene: scene]) { _, scene in scene }.mapValues { texture in Pass.Plan.Resource.texture(texture, version: version) }
        let fitted = regions.indices.filter { index in returningTables && regions[index].table == nil }
        let making = Set(fitted.compactMap { index in Self.table(index) })
        let rows = regions.map { region in imaging_match_region(change: region.change, references: UInt32(region.references.count), anchors: UInt32(region.anchors.count)) }
        return unsafe Pass.Plan(imaging_match_plan, reading: reading, writing: [.picture: .texture(picture)], making: making, library: .imaging) { [fit, anchors = regions.flatMap(\.anchors)] arena in
            unsafe imaging_match(fit: fit, regions: arena.buffer(rows), region_count: rows.count, anchors: arena.buffer(anchors), anchor_count: anchors.count)
        }
    }

    public static func table(of region: Int, in results: Pass.Plan.Results) -> (any MTLTexture)? { table(region).flatMap { role in results[role] }?.texture }

    package func requireRegions() throws(RenderingError) {
        let (most, mostReferences, mostAnchors) = (Int(imaging_match_regions), Int(imaging_match_references), Int(imaging_color_moves_limit.rows.rawValue))
        try RenderingError.require((1...most).contains(regions.count), .capacity(regions.count, limit: most))
        let counts = regions.reduce((references: 0, anchors: 0)) { counts, region in (counts.references + region.references.count, max(counts.anchors, region.anchors.count)) }
        try RenderingError.require(counts.references <= mostReferences, .capacity(counts.references, limit: mostReferences))
        try RenderingError.require(counts.anchors <= mostAnchors, .capacity(counts.anchors, limit: mostAnchors))
        try RenderingError.require(regions.allSatisfy { region in region.table != nil || !region.references.isEmpty }, .requiredInput)
    }

    private static func table(_ region: Int) -> imaging_match_role? {
        (0..<Int(imaging_match_regions)).contains(region) ? imaging_match_role(rawValue: imaging_match_role.changes.rawValue + UInt32(region)) : nil
    }
}
