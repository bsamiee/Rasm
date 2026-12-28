public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_structure {
    public init(deviation: Float) { self.init(deviation: deviation, faint: imaging_structure_faint) }

    public func plan(of guides: [imaging_structure_role: any MTLTexture], into form: any MTLTexture) -> Pass.Plan {
        Pass.Plan(imaging_structure_plan, self, reading: guides.mapValues { .texture($0) }, writing: [.form: .texture(form)], library: .imaging)
    }
}

extension imaging_stripe_field {
    public func solved(
        over size: SIMD2<Int>, following form: (any MTLTexture)? = nil, tone: (any MTLTexture)? = nil, outlines: (any MTLTexture)? = nil, motion: (any MTLTexture)? = nil,
        stream: Pass.Plan.Stream? = nil, into surface: (SIMD2<Int>) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> (stripes: any MTLTexture, waves: any MTLTexture, pass: Pass) {
        let closest = imaging_stripes_crowded(rows)
        func side(_ whole: Int) -> Int { Int(imaging_stripes_side(UInt32(whole), rows.spacing, closest)) }
        let grid = SIMD2(side(size.x), side(size.y))
        let (stripes, waves) = (try surface(grid), try surface(grid))
        let reading: [imaging_stripes_role: (any MTLTexture)?] = [.form: form, .tone: tone, .outlines: outlines, .motion: motion]
        let plan = Pass.Plan(
            imaging_stripes_plan, self, size: size, reading: reading.mapValues { picture in picture.map { .texture($0) } }, writing: [.stripes: .texture(stripes), .waves: .texture(waves)],
            stream: stream, library: .imaging)
        return (stripes, waves, .plan(plan))
    }
}
