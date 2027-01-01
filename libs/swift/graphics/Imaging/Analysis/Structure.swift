public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_structure {
    public init(deviation: Float) { self.init(deviation: deviation, faint: imaging_structure_faint) }

    public func plan(of guides: [imaging_structure_role: any MTLTexture], into form: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_structure_plan, self, sampling: guides, writing: [.form: form])
    }
}

extension imaging_course {
    public static func form(
        hand: Float = 0, following: Float = 1, smoothing: Float = 0.006, contrast: Float = 0, bordering: Float = 0, faint: Float = imaging_structure_faint, slack: Float = 0.5, interval: Float = 0,
        motion: shading_motion_field = .init()
    ) -> Self { Self(hand: hand, following: following, bordering: bordering, smoothing: smoothing, faint: faint, contrast: contrast, slack: slack, interval: interval, motion: motion) }
}

extension imaging_guide: @retroactive CodingKeyRepresentable {}

extension [imaging_guide: any MTLTexture] {
    func roles<Role: RawRepresentable<UInt32> & Hashable>(from first: Role) -> [Role: any MTLTexture] {
        .init(uniqueKeysWithValues: compactMap { guide, picture in Role(rawValue: first.rawValue + guide.rawValue).map { role in (role, picture) } })
    }
}

extension imaging_stripes {
    public func solved(
        over size: SIMD2<Int>, led guides: [imaging_guide: any MTLTexture] = [:], tone: (any MTLTexture)? = nil, stream: Pass.Plan.Stream? = nil,
        into surface: (SIMD2<Int>) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> (stripes: any MTLTexture, waves: any MTLTexture, pass: Pass) {
        try RenderingError.require(size.min() > 0 && size.max() <= Int(UInt32.max), .parameters)
        let closest = imaging_stripes_crowded(self)
        func side(_ whole: Int) -> Int { Int(imaging_stripes_side(UInt32(whole), spacing, closest)) }
        let grid = SIMD2(side(size.x), side(size.y))
        let (stripes, waves) = (try surface(grid), try surface(grid))
        var reading = guides.roles(from: imaging_stripes_role.guides)
        reading[.tone] = tone
        let plan = Pass.Plan(unsafe imaging_stripes_plan, self, size: size, sampling: reading, writing: [.stripes: stripes, .waves: waves], stream: stream)
        return (stripes, waves, .plan(plan))
    }
}
