public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_structure {
    public init(deviation: Float) { self.init(deviation: deviation, faint: imaging_structure_faint) }

    public func plan(of guides: [imaging_structure_role: any MTLTexture], into form: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_structure_plan, self, reading: guides.mapValues { .texture($0) }, writing: [.form: .texture(form)], library: .imaging)
    }
}

extension imaging_course {
    public static func form(hand: Float = 0, following: Float = 1, smoothing: Float = 0.006, contrast: Float = 0) -> Self {
        Self(hand: hand, following: following, bordering: 0, smoothing: smoothing, faint: imaging_structure_faint, contrast: contrast, slack: 0.5, interval: 0, motion: shading_motion_field())
    }
}

extension [imaging_guide: any MTLTexture] {
    internal func roles<Role: RawRepresentable<UInt32> & Hashable>(from first: Role) -> [Role: any MTLTexture] {
        Dictionary(uniqueKeysWithValues: compactMap { guide, picture in Role(rawValue: first.rawValue + guide.rawValue).map { role in (role, picture) } })
    }
}

extension imaging_stripes {
    public func solved(
        over size: SIMD2<Int>, led guides: [imaging_guide: any MTLTexture] = [:], tone: (any MTLTexture)? = nil, stream: Pass.Plan.Stream? = nil,
        into surface: (SIMD2<Int>) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> (stripes: any MTLTexture, waves: any MTLTexture, pass: Pass) {
        let closest = imaging_stripes_crowded(self)
        func side(_ whole: Int) -> Int { Int(imaging_stripes_side(UInt32(whole), spacing, closest)) }
        let grid = SIMD2(side(size.x), side(size.y))
        let (stripes, waves) = (try surface(grid), try surface(grid))
        let toned: [imaging_stripes_role: any MTLTexture] = tone.map { tone in [.tone: tone] } ?? [:]
        let reading = guides.roles(from: imaging_stripes_role.guides).merging(toned) { guide, _ in guide }
        let plan = Pass.Plan(
            unsafe imaging_stripes_plan, self, size: size, reading: reading.mapValues { .texture($0) }, writing: [.stripes: .texture(stripes), .waves: .texture(waves)], stream: stream,
            library: .imaging)
        return (stripes, waves, .plan(plan))
    }
}
