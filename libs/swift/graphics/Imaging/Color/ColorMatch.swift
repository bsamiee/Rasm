public import Color
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ColorMatch: Sendable {
    @MemberwiseInit(.public) public struct Reference: Sendable {
        public var picture: any MTLTexture
        public var matte: (any MTLTexture)? = nil
    }

    @MemberwiseInit(.public) public struct Region: Sendable {
        public var references: [Reference]
        public var change: Color_match = .standard
        public var anchors: [Imaging_color_move] = []
        public var matte: (any MTLTexture)? = nil
        public var table: (any MTLTexture)? = nil
    }

    public var regions: [Region]
    public var fit: imaging_match_fit = .standard
    public var kept: (any MTLTexture)? = nil

    // --- [PASSES]

    public func plan(of scene: any MTLTexture, version: UInt64? = nil, returningTables: Bool = false, into picture: any MTLTexture) -> Pass.Plan {
        let pictures: [(imaging_match_role?, (any MTLTexture)?)] = [(.scene, scene), (.kept, kept)]
        let guides = regions.enumerated().flatMap { index, region -> [(imaging_match_role?, (any MTLTexture)?)] in
            [(Self.role(.mattes, index), region.matte), (Self.role(.changes, index), region.table)]
        }
        let references = regions.flatMap(\.references).enumerated().flatMap { index, reference -> [(imaging_match_role?, (any MTLTexture)?)] in
            [(Self.role(.references, index), reference.picture), (Self.role(.reference_mattes, index), reference.matte)]
        }
        let bound = [pictures, guides, references].joined().compactMap { role, texture in role.map { role in (role, texture) } }
        let reading = Dictionary(bound) { first, _ in first }.mapValues { texture in texture.map { texture in Pass.Plan.Resource.texture(texture, version: version) } }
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

    public func cube(
        of region: Int = 0, matching scene: any MTLTexture, covering gamut: Gamut = .displayP3, size: Int = 49, using renderer: Renderer
    ) async throws(RenderingError) -> ColorCube {
        try RenderingError.require(regions.indices.contains(region), .parameters)
        let (fitted, matched) = (Self(regions: [regions[region]], fit: fit), try ImageGPU.surface(scene, format: .rgba16Float))
        return try await ColorCube(covering: gamut, upTo: fit.peak, size: size, using: renderer) { lattice, shown, graph throws(RenderingError) in
            let results = try graph.encode(fitted.plan(of: scene, returningTables: true, into: matched))
            let change = Region(references: [], change: fitted.regions[0].change, anchors: fitted.regions[0].anchors, table: Self.table(of: 0, in: results))
            try graph.encode(Self(regions: [change], fit: fit).plan(of: lattice, into: shown))
        }
    }

    public static func table(of region: Int, in results: Pass.Plan.Results) -> (any MTLTexture)? { role(.changes, region).flatMap { role in results[role] }?.texture }

    private static func role(_ first: imaging_match_role, _ index: Int) -> imaging_match_role? { imaging_match_role(rawValue: first.rawValue + UInt32(index)) }
}
