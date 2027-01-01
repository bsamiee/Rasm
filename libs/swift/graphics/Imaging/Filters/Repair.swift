internal import Color
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_repair_donor {
    public init(_ evidence: imaging_repair_evidence, offset: SIMD2<Float> = .zero, motion: shading_motion_field = .init(), seconds: Float = 1) {
        self.init(motion: motion, seconds: seconds, offset: .init(x: offset.x, y: offset.y), evidence: evidence)
    }
}

extension imaging_patch_search {
    public init(within reach: Float, along course: SIMD2<Float> = SIMD2(1, 0), aside: Float? = nil, radius: UInt32 = 3, faith: Float = 0.2, spread: Float = 0.5, seed: UInt32 = 0) {
        self.init(along: .init(x: course.x, y: course.y), aside: aside ?? reach, reach: reach, radius: radius, faith: faith, spread: spread, seed: seed)
    }
}

extension imaging_repair_grain {
    public init(amount: Float, sizes: UInt32 = 5, smoothShare: Float = 0.1, clipping: Float = 0.95) {
        self.init(amount: amount, sizes: sizes, measurement: .init(share: smoothShare, clipping: clipping))
    }
}

extension imaging_picture_repair {
    public init(
        matching patches: imaging_patch_search?, widest: Float? = nil, rounds: UInt32 = 3, stage: imaging_repair_stage = .density, black: Float = 0.002, sampling: shading_texture_filter = .nearest,
        grain: imaging_repair_grain = .init(amount: 0), origin: shading_kernel_origin = .init()
    ) {
        let repair = imaging_repair(stage: stage, black: black, sampling: sampling, donors: 0, donor: (.init(), .init()))
        self.init(repair: repair, search: patches ?? .init(within: 0), searches: patches == nil ? 0 : 1, widest: widest ?? 0, rounds: rounds, origin: origin, grain: grain)
    }

    public var donorLimit: Int { max(0, Int(imaging_repair_most_donors) - Int(searches)) }

    public func taking(_ donors: [imaging_repair_donor]) throws(RenderingError) -> Self {
        try RenderingError.require(searches <= 1 && donors.count <= donorLimit, .capacity(donors.count, limit: donorLimit))
        var record = self
        (record.repair.donors, record.repair.donor) = (UInt32(donors.count), (donors.first ?? .init(), donors.dropFirst().first ?? .init()))
        return record
    }

    public func plan(
        of picture: any MTLTexture, marked holes: any MTLTexture, from donors: [(record: imaging_repair_donor, picture: any MTLTexture, motion: (any MTLTexture)?)]? = nil,
        within allowed: (any MTLTexture)? = nil, reading held: [imaging_repair_role: any MTLTexture] = [:], into repaired: any MTLTexture, keeping findings: [imaging_repair_role: any MTLTexture] = [:]
    ) throws(RenderingError) -> Pass.Plan {
        let record: Self
        switch donors {
        case let donors?: record = try taking(donors.map(\.record))
        case nil:
            let total = Int(repair.donors) + Int(searches)
            try RenderingError.require(searches <= 1 && total <= Int(imaging_repair_most_donors), .capacity(total, limit: Int(imaging_repair_most_donors)))
            record = self
        }
        let (first, second) = (donors?.first, donors?.dropFirst().first)
        let reading: [imaging_repair_role: (any MTLTexture)?] = [
            .picture: picture, .holes: holes, .first: first?.picture, .second: second?.picture, .first_motion: first?.motion, .second_motion: second?.motion, .allowed: allowed
        ]
        let inputs = reading.compactMapValues(\.self).merging(held) { given, _ in given }
        let roles: [(picture: imaging_repair_role, motion: imaging_repair_role)] = [(.first, .first_motion), (.second, .second_motion)]
        let complete = roles.enumerated().allSatisfy { index, role in index < record.repair.donors ? inputs[role.picture] != nil : inputs[role.picture] == nil && inputs[role.motion] == nil }
        try RenderingError.require(complete, .requiredInput)
        return Pass.Plan(unsafe imaging_repair_plan, record, sampling: inputs, writing: findings.merging([.repaired: repaired]) { _, repaired in repaired })
    }
}

extension imaging_defects {
    public static let standard = Self(.init(light: .init(Gamut.sRGB.luminanceWeights), threshold: 0.3, softness: 0.25, reach: 20, isolation: 6, dark: 1, bright: 1), spots: 4, growth: 2)

    public init(_ search: imaging_defect_search, spots: Float = 3, growth: Float = 1) { self.init(search: search, spots: spots, growth: growth) }

    public func plan(
        of picture: any MTLTexture, between frames: (before: (picture: any MTLTexture, motion: (any MTLTexture)?), after: (picture: any MTLTexture, motion: (any MTLTexture)?))? = nil,
        keeping kept: (any MTLTexture)? = nil, into marks: any MTLTexture
    ) -> Pass.Plan {
        let reading: [imaging_defects_role: (any MTLTexture)?] = [
            .picture: picture, .before: frames?.before.picture, .after: frames?.after.picture, .before_motion: frames?.before.motion, .after_motion: frames?.after.motion, .kept: kept
        ]
        return Pass.Plan(unsafe imaging_defects_plan, self, sampling: reading, writing: [.marks: marks])
    }
}
