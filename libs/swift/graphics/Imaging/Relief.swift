public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Relief_domain {
    public init(texelSize: SIMD2<Float>, across: metal_wrap_mode_code = .clamp, down: metal_wrap_mode_code = .clamp) { self.init(texel_size: texelSize, across: across, down: down) }
}

// --- [MEASURES]

extension imaging_relief {
    public init(over domain: Relief_domain, channel: UInt32 = 0, part: imaging_relief_part = .init()) {
        self.init()
        (self.domain, self.channel, self.part) = (domain, channel, part)
    }

    public func plan(
        of pictures: [imaging_relief_role: any MTLTexture], carrying planes: [any MTLTexture] = [], into measures: [imaging_relief_role: any MTLTexture] = [:], carried: [any MTLTexture] = [],
        making: Set<imaging_relief_role> = []
    ) throws(RenderingError) -> Pass.Plan {
        let reading = try pictures.merging(imaging_relief_role.planes.numbering(planes, limit: Int(relief_planes))) { given, _ in given }
        let writing = try measures.merging(imaging_relief_role.carried.numbering(carried, limit: Int(relief_planes))) { given, _ in given }
        return Pass.Plan(imaging_relief_plan, self, reading: reading.mapValues { .texture($0) }, writing: writing.mapValues { .texture($0) }, making: making, library: .imaging)
    }
}

// --- [SHAPES]

extension imaging_outline {
    public init(over domain: Relief_domain, channel: UInt32 = 0, level: Float = 0.5) { self.init(domain: domain, boundary: .init(level: level, channel: channel)) }

    public func plan(of mask: any MTLTexture, covered: (any MTLTexture)? = nil, charts: (any MTLTexture)? = nil, into distance: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_outline_role: (any MTLTexture)?] = [.mask: mask, .coverage: covered, .charts: charts]
        return Pass.Plan(imaging_outline_plan, self, reading: reading.mapValues { texture in texture.map { .texture($0) } }, writing: [.distance: .texture(distance)], library: .imaging)
    }
}

extension imaging_region_search {
    public init(
        over domain: Relief_domain, holding values: ClosedRange<Float>, channel: UInt32 = 0, steppingAtMost step: Float = .infinity, joiningCorners: Bool = false, capacity: UInt32 = 0,
        stock: Region_stock = .init()
    ) {
        let rule = Region_rule(low: values.lowerBound, high: values.upperBound, step: step, channel: channel, diagonal: joiningCorners ? 1 : 0, capacity: capacity)
        self.init(domain: domain, rule: rule, stock: stock)
    }

    public func plan(
        of values: any MTLTexture, reading held: [imaging_region_role: Pass.Plan.Resource] = [:], into results: [imaging_region_role: Pass.Plan.Resource] = [:], making: Set<imaging_region_role> = [],
        stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan {
        Pass.Plan(
            imaging_regions_plan, self, size: SIMD2(values.width, values.height), reading: held.merging([.values: .texture(values)]) { _, values in values }.mapValues(Optional.some), writing: results,
            making: making, stream: stream, library: .imaging)
    }
}

// --- [CHARTS]

extension imaging_padding {
    public init(reaching reach: UInt32, channel: UInt32 = 3, above threshold: Float = 0, numbers: imaging_padding_numbers = .real) {
        self.init()
        (self.reach, self.channel, self.threshold, self.numbers) = (reach, channel, threshold, numbers)
    }

    public func plan(
        of planes: [any MTLTexture], covered mask: any MTLTexture, continuing rows: [imaging_continuation] = [], in far: (mask: any MTLTexture, planes: [any MTLTexture])? = nil,
        into padded: [any MTLTexture]
    ) throws(RenderingError) -> Pass.Plan {
        let limit = Int(relief_planes)
        let masks: [imaging_padding_role: (any MTLTexture)?] = [.mask: mask, .far_mask: far?.mask]
        let near = try imaging_padding_role.planes.numbering(planes, limit: limit).mapValues(Optional.some)
        let beyond = try imaging_padding_role.far_planes.numbering(far?.planes ?? [], limit: limit).mapValues(Optional.some)
        let pictures = masks.merging(near) { mask, _ in mask }.merging(beyond) { held, _ in held }.mapValues { texture in texture.map { Pass.Plan.Resource.texture($0) } }
        let writing = try imaging_padding_role.padded.numbering(padded, limit: limit).mapValues { Pass.Plan.Resource.texture($0) }
        var record = self
        record.continuations = UInt32(rows.count)
        return Pass.Plan(
            imaging_padding_plan, record, size: padded.first.map { SIMD2($0.width, $0.height) }, reading: pictures.merging([.continuations: rows.isEmpty ? nil : .array(rows)]) { held, _ in held },
            writing: writing, library: .imaging)
    }
}

// --- [WEAR]

extension imaging_erosion {
    public init(of ground: imaging_erosion_ground, in storm: imaging_erosion_storm, over domain: Relief_domain) { self.init(domain: domain, process: .init(storm: storm, ground: ground)) }

    public func plan(
        of levels: any MTLTexture, reading measures: [imaging_erosion_role: any MTLTexture] = [:], into results: [imaging_erosion_role: any MTLTexture] = [:], making: Set<imaging_erosion_role> = []
    ) -> Pass.Plan {
        Pass.Plan(
            imaging_erosion_plan, self, size: SIMD2(levels.width, levels.height), reading: measures.merging([.levels: levels]) { _, levels in levels }.mapValues { .texture($0) },
            writing: results.mapValues { .texture($0) }, making: making, library: .imaging)
    }
}
