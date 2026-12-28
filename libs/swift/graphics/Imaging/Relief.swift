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
    public init(over domain: Relief_domain, channel: UInt32 = 0, region: Sample_region = .init(), isComplete: Bool = false) {
        self.init()
        (self.domain, self.channel, self.region, self.complete) = (domain, channel, region, isComplete ? 1 : 0)
    }

    public func plan(
        of pictures: [imaging_relief_role: any MTLTexture], carrying planes: [any MTLTexture] = [], into measures: [imaging_relief_role: any MTLTexture] = [:], carried: [any MTLTexture] = [],
        making: Set<imaging_relief_role> = []
    ) throws(RenderingError) -> Pass.Plan {
        let reading = try imaging_relief_role.planes.resources(following: planes, beside: pictures, limit: Int(relief_planes))
        let writing = try imaging_relief_role.carried.resources(following: carried, beside: measures, limit: Int(relief_planes))
        return Pass.Plan(unsafe imaging_relief_plan, self, reading: reading, writing: writing, making: making, library: .imaging)
    }
}

// --- [SHAPES]

extension imaging_outline {
    public init(over domain: Relief_domain, channel: UInt32 = 0, level: Float = 0.5) {
        self.init()
        (self.domain, self.boundary) = (domain, .init(level: level, channel: channel))
    }

    public func plan(
        of mask: any MTLTexture, covered: (any MTLTexture)? = nil, charts: (any MTLTexture)? = nil, positions: (any MTLTexture)? = nil, continuing rows: [imaging_continuation] = [],
        into distance: any MTLTexture
    ) -> Pass.Plan {
        let pictures: [imaging_outline_role: (any MTLTexture)?] = [.mask: mask, .coverage: covered, .charts: charts, .positions: positions]
        let reading = pictures.mapValues { texture in texture.map { Pass.Plan.Resource.texture($0) } }.merging([.continuations: rows.isEmpty ? nil : .array(rows)]) { held, _ in held }
        var record = self
        record.continuations = UInt32(rows.count)
        return Pass.Plan(unsafe imaging_outline_plan, record, reading: reading, writing: [.distance: .texture(distance)], library: .imaging)
    }
}

extension imaging_region_search {
    public init(
        over domain: Relief_domain, holding values: ClosedRange<Float>, channel: UInt32 = 0, steppingAtMost step: Float = .infinity, joiningCorners: Bool = false, capacity: UInt32 = 0,
        stock: Region_stock = .init()
    ) {
        let rule = Region_rule(low: values.lowerBound, high: values.upperBound, step: step, channel: channel, diagonal: joiningCorners ? 1 : 0, capacity: capacity)
        self.init(domain: domain, rule: rule, stock: stock, continuations: 0)
    }

    public func plan(
        of values: any MTLTexture, reading held: [imaging_region_role: Pass.Plan.Resource] = [:], continuing rows: [imaging_continuation] = [],
        into results: [imaging_region_role: Pass.Plan.Resource] = [:], making: Set<imaging_region_role> = [], stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan {
        let stated: [imaging_region_role: Pass.Plan.Resource?] = [.values: .texture(values), .continuations: rows.isEmpty ? nil : .array(rows)]
        var record = self
        record.continuations = UInt32(rows.count)
        return Pass.Plan(
            unsafe imaging_regions_plan, record, size: SIMD2(values.width, values.height), reading: held.mapValues(Optional.some).merging(stated) { _, stated in stated }, writing: results, making: making,
            stream: stream, library: .imaging)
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
        let near = try imaging_padding_role.planes.resources(following: planes, beside: [.mask: mask, .far_mask: far?.mask], limit: limit)
        let pictures: [imaging_padding_role: Pass.Plan.Resource?] = try near.merging(imaging_padding_role.far_planes.resources(following: far?.planes ?? [], limit: limit)) { held, _ in held }
        let writing = try imaging_padding_role.padded.resources(following: padded, limit: limit)
        var record = self
        record.continuations = UInt32(rows.count)
        return Pass.Plan(
            unsafe imaging_padding_plan, record, size: padded.first.map { SIMD2($0.width, $0.height) }, reading: pictures.merging([.continuations: rows.isEmpty ? nil : .array(rows)]) { held, _ in held },
            writing: writing, library: .imaging)
    }
}

// --- [WEAR]

extension imaging_erosion {
    public init(of ground: imaging_erosion_ground, in storm: imaging_erosion_storm, over domain: Relief_domain) {
        self.init(domain: domain, process: .init(storm: storm, ground: ground), continuations: 0)
    }

    public func plan(
        of levels: any MTLTexture, reading measures: [imaging_erosion_role: any MTLTexture] = [:], continuing rows: [imaging_continuation] = [],
        into results: [imaging_erosion_role: any MTLTexture] = [:], making: Set<imaging_erosion_role> = []
    ) -> Pass.Plan {
        let stated: [imaging_erosion_role: Pass.Plan.Resource?] = [.levels: .texture(levels), .continuations: rows.isEmpty ? nil : .array(rows)]
        let read = measures.mapValues { measure in Pass.Plan.Resource?.some(.texture(measure)) }
        var record = self
        record.continuations = UInt32(rows.count)
        return Pass.Plan(
            unsafe imaging_erosion_plan, record, size: SIMD2(levels.width, levels.height), reading: read.merging(stated) { _, stated in stated },
            writing: results.mapValues { .texture($0) }, making: making, library: .imaging)
    }
}
