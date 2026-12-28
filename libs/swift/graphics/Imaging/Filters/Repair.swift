public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Picture_repair {
    public func plan(
        of picture: any MTLTexture, marked holes: any MTLTexture, from donors: [(picture: any MTLTexture, motion: (any MTLTexture)?)] = [], within allowed: (any MTLTexture)? = nil,
        into repaired: any MTLTexture, evidence: (any MTLTexture)? = nil
    ) -> Pass.Plan {
        let (first, second) = (donors.first, donors.dropFirst().first)
        let reading: [imaging_repair_role: (any MTLTexture)?] = [
            .picture: picture, .holes: holes, .first: first?.picture, .second: second?.picture, .first_motion: first?.motion, .second_motion: second?.motion, .allowed: allowed
        ]
        let writing: [imaging_repair_role: (any MTLTexture)?] = [.repaired: repaired, .evidence: evidence]
        return Pass.Plan(
            imaging_repair_plan, self, reading: reading.mapValues { $0.map { .texture($0) } }, writing: writing.compactMapValues { $0.map { .texture($0) } }, library: .imaging)
    }
}

extension imaging_defects {
    public func plan(of picture: any MTLTexture, between frames: (before: any MTLTexture, after: any MTLTexture)? = nil, into marks: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_defects_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .before: frames.map { .texture($0.before) }, .after: frames.map { .texture($0.after) }]
        return Pass.Plan(imaging_defects_plan, self, reading: reading, writing: [.marks: .texture(marks)], library: .imaging)
    }
}
