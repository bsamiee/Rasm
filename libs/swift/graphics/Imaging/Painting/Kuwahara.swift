public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_kuwahara: NativeRecord {
    public init(radius: Float, sharpness: Float = 8, eccentricity: Float = 1, uniformity: Float = 0.0031, least: Float = 0, hold: Float = 0, across changes: ClosedRange<Float> = 0.015...0.15) {
        self.init(
            radius: radius, least: least, sharpness: sharpness, eccentricity: eccentricity, uniformity: uniformity, hold: hold, faintest: changes.lowerBound, strongest: changes.upperBound, labeled: 0)
    }

    public func plan(
        of picture: any MTLTexture, radii: (any MTLTexture)? = nil, regions: (any MTLTexture)? = nil, along form: (any MTLTexture)? = nil, into target: any MTLTexture
    ) -> Pass.Plan {
        let fields: [imaging_kuwahara_role: (any MTLTexture)?] = [.picture: picture, .radii: radii, .regions: regions, .form: form]
        var record = self
        record.labeled = regions.labeled
        return Pass.Plan(imaging_kuwahara_plan, record, reading: fields.mapValues { field in field.map { .texture($0) } }, writing: [.finished: .texture(target)], library: .imaging)
    }
}

extension Optional where Wrapped == any MTLTexture { internal var labeled: UInt32 { self.map { [.r8Uint, .r16Uint, .r32Uint].contains($0.pixelFormat) ? 1 : 0 } ?? 0 } }
