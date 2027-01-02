public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_relief_domain {
    public init(texelSize: SIMD2<Float>, across: shading_texture_wrap = .clamp, down: shading_texture_wrap = .clamp) { self.init(texel_size: texelSize, across: across, down: down) }
}

// --- [POTENTIALS]

extension imaging_poisson_problem {
    public init(
        channels: UInt32, cycles: UInt32 = 8, load: SIMD4<Float> = .zero, pitch: SIMD2<Float> = .one, screening: Float = 0, across: imaging_poisson_edge = .closed, down: imaging_poisson_edge = .closed
    ) { self.init(load: load, pitch: pitch, screening: screening, across: across, down: down, channels: channels, cycles: cycles) }

    public func plan(
        source: (any MTLTexture)? = nil, slopes: (any MTLTexture)? = nil, guide: (any MTLTexture)? = nil, mask: (any MTLTexture)? = nil, held: (any MTLTexture)? = nil, joints: (any MTLTexture)? = nil,
        into result: any MTLTexture
    ) -> Pass.Plan {
        Pass.Plan(
            unsafe imaging_poisson_plan, self, sampling: [imaging_poisson_role.source: source, .slopes: slopes, .guide: guide, .mask: mask, .held: held, .joints: joints], writing: [.result: result])
    }
}

// --- [MEASURES]

extension imaging_relief {
    public init(over domain: imaging_relief_domain, channel: UInt32 = 0, region: shading_sample_region = .init(), isComplete: Bool = false, cycles: UInt32 = 2) {
        self.init()
        (self.domain, self.channel, self.region, self.complete, self.cycles) = (domain, channel, region, isComplete ? 1 : 0, cycles)
    }

    public func plan(
        of pictures: [imaging_relief_role: any MTLTexture], carrying planes: [any MTLTexture] = [], into measures: [imaging_relief_role: any MTLTexture] = [:], carried: [any MTLTexture] = [],
        continuing rows: [imaging_continuation] = [], making: Set<imaging_relief_role> = []
    ) throws(RenderingError) -> Pass.Plan {
        var reading = try imaging_relief_role.planes.resources(following: planes, beside: pictures, limit: Int(imaging_relief_planes))
        reading[.continuations] = rows.isEmpty ? nil : .array(rows)
        let writing = try imaging_relief_role.carried.resources(following: carried, beside: measures, limit: Int(imaging_relief_planes))
        var record = self
        record.continuations = UInt32(clamping: rows.count)
        return Pass.Plan(unsafe imaging_relief_plan, record, reading: reading, writing: writing, making: making, library: .imaging)
    }
}

// --- [SHAPES]

extension imaging_region_search {
    public init(
        over domain: imaging_relief_domain, holding values: ClosedRange<Float>, channel: UInt32 = 0, steppingAtMost step: Float = .infinity, joiningCorners: Bool = false, capacity: UInt32 = 0,
        stock: imaging_region_stock = .init()
    ) {
        let rule = imaging_region_rule(low: values.lowerBound, high: values.upperBound, step: step, channel: channel, diagonal: joiningCorners ? 1 : 0, capacity: capacity)
        self.init(domain: domain, rule: rule, stock: stock, continuations: 0)
    }

    public func plan(
        of values: any MTLTexture, reading held: [imaging_region_role: Pass.Plan.Resource] = [:], continuing rows: [imaging_continuation] = [],
        into results: [imaging_region_role: Pass.Plan.Resource] = [:], making: Set<imaging_region_role> = [], stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan {
        var reading = held
        reading[.values] = .texture(values)
        reading[.continuations] = rows.isEmpty ? nil : .array(rows)
        var record = self
        record.continuations = UInt32(clamping: rows.count)
        return Pass.Plan(unsafe imaging_regions_plan, record, size: values.extent, reading: reading, writing: results, making: making, stream: stream, library: .imaging)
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
        let limit = Int(imaging_relief_planes)
        let near = try imaging_padding_role.planes.resources(following: planes, beside: [.mask: mask, .far_mask: far?.mask], limit: limit)
        var pictures = try near.merging(imaging_padding_role.far_planes.resources(following: far?.planes ?? [], limit: limit)) { held, _ in held }
        pictures[.continuations] = rows.isEmpty ? nil : .array(rows)
        let writing = try imaging_padding_role.padded.resources(following: padded, limit: limit)
        var record = self
        record.continuations = UInt32(clamping: rows.count)
        return Pass.Plan(unsafe imaging_padding_plan, record, reading: pictures, writing: writing, library: .imaging)
    }
}

// --- [WEAR]

extension imaging_erosion {
    public init(of ground: imaging_erosion_ground, in storm: imaging_erosion_storm, over domain: imaging_relief_domain, reach: SIMD2<Float> = .zero) {
        self.init(domain: domain, process: .init(storm: storm, ground: ground), continuations: 0, reach: reach)
    }

    public func plan(
        of levels: any MTLTexture, reading measures: [imaging_erosion_role: any MTLTexture] = [:], continuing rows: [imaging_continuation] = [],
        into results: [imaging_erosion_role: any MTLTexture] = [:], making: Set<imaging_erosion_role> = []
    ) -> Pass.Plan {
        var reading = measures.resources
        reading[.levels] = .texture(levels)
        reading[.continuations] = rows.isEmpty ? nil : .array(rows)
        var record = self
        record.continuations = UInt32(clamping: rows.count)
        return Pass.Plan(unsafe imaging_erosion_plan, record, size: levels.extent, reading: reading, writing: results.resources, making: making, library: .imaging)
    }
}
