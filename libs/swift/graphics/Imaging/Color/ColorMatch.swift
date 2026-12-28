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

    // --- [PASSES]

    public func plan(of scene: any MTLTexture, version: UInt64? = nil, returningTables: Bool = false, into picture: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        let pictures: [(imaging_match_role?, FieldPicture?)] = [(.scene, .texture(scene)), (.kept, kept?.holding(.data))]
        let guides = regions.enumerated().flatMap { index, region -> [(imaging_match_role?, FieldPicture?)] in
            [(Self.role(.mattes, index), region.matte?.holding(.data)), (Self.role(.changes, index), region.table?.holding(.data))]
        }
        let references = regions.flatMap(\.references).enumerated().flatMap { index, reference -> [(imaging_match_role?, FieldPicture?)] in
            [(Self.role(.references, index), reference.picture), (Self.role(.reference_mattes, index), reference.matte?.holding(.data))]
        }
        let bound = [pictures, guides, references].joined().compactMap { role, picture in role.map { role in (role, picture) } }
        let reading = try Dictionary(bound) { first, _ in first }.compactMapValues(\.self).mapValues { picture throws(RenderingError) in
            Pass.Plan.Resource?.some(.texture(try picture.texture(on: scene.device), version: version))
        }
        let fitted = regions.indices.filter { index in returningTables && regions[index].table == nil }
        let making = Set(fitted.compactMap { index in Self.role(.changes, index) })
        let rows = regions.map { region in imaging_match_region(change: region.change, references: UInt32(region.references.count), anchors: UInt32(region.anchors.count)) }
        return Pass.Plan(reading: reading, writing: [.picture: .texture(picture)], making: making, library: .imaging) { [fit, anchors = regions.flatMap(\.anchors)] request, storage, size, refusal in
            rows.withUnsafeBufferPointer { rows in
                anchors.withUnsafeBufferPointer { anchors in
                    unsafe withUnsafePointer(to: imaging_match(fit: fit, regions: rows.baseAddress, region_count: rows.count, anchors: anchors.baseAddress, anchor_count: anchors.count)) { match in
                        unsafe imaging_match_plan(match, request, storage, size, refusal)
                    }
                }
            }
        }
    }

    public static func table(of region: Int, in results: Pass.Plan.Results) -> (any MTLTexture)? { role(.changes, region).flatMap { role in results[role] }?.texture }

    private static func role(_ first: imaging_match_role, _ index: Int) -> imaging_match_role? { imaging_match_role(rawValue: first.rawValue + UInt32(index)) }
}
