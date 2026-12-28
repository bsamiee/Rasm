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
        let mattes = regions.enumerated().map { index, region in (Self.role(.mattes, index), region.matte) }
        let tables = regions.enumerated().map { index, region in (Self.role(.changes, index), region.table) }
        let references = regions.flatMap(\.references).enumerated().flatMap { index, reference in
            [(Self.role(.references, index), reference.picture), (Self.role(.reference_mattes, index), reference.matte)]
        }
        let bound = ([(.scene, scene), (.kept, kept)] + mattes + tables + references).compactMap { role, texture in role.map { role in (role, texture) } }
        let reading = Dictionary(bound) { first, _ in first }.mapValues { texture in texture.map { texture in Pass.Plan.Resource.texture(texture, version: version) } }
        let making = returningTables ? Set(tables.filter { _, table in table == nil }.compactMap(\.0)) : []
        let rows = regions.map { region in imaging_match_region(change: region.change, references: UInt32(region.references.count), anchors: UInt32(region.anchors.count)) }
        return Pass.Plan(reading: reading, writing: [.picture: .texture(picture)], making: making, library: .imaging) { [fit, anchors = regions.flatMap(\.anchors)] request, storage, size, refusal in
            unsafe rows.withUnsafeBufferPointer { rows in
                unsafe anchors.withUnsafeBufferPointer { anchors in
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_match_fit { public static let standard = Self(rounds: 12, side: 25, smoothing: 2, seed: 0, adaptation: 0.75, span: 1.25, clipping: 0.98, peak: 1) }

extension Color_match {
    public static let standard = Self(
        strength: 0.65, tone: 1, color: 1, limit: 0.25, neutral_protection: 0.75, neutral_reach: 0.03, protected_color: .init(x: 0.7, y: 0.05, z: 0.06), protected_reach: 0.1, protection: 0.75)
}
