public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_diffraction: NativeRecord {
    public var version: UInt64 {
        var hasher = Hasher()
        withUnsafeBytes(of: self) { bytes in unsafe hasher.combine(bytes: bytes) }
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    public func plan(through opening: (any MTLTexture)? = nil, into picture: any MTLTexture, reaching reach: (any MTLTexture)? = nil) -> Pass.Plan {
        let reading: [imaging_diffraction_role: Pass.Plan.Resource?] = [.aperture: opening.map { .texture($0) }]
        let writing: [imaging_diffraction_role: any MTLTexture] = [.picture: picture].merging(reach.map { reach in [.reach: reach] } ?? [:]) { picture, _ in picture }
        return Pass.Plan(imaging_diffraction_plan, self, reading: reading, writing: writing.mapValues { texture in .texture(texture) }, library: .imaging)
    }
}

extension imaging_convolution {
    public func plan(of scene: any MTLTexture, spread: any MTLTexture, version: UInt64? = nil, into picture: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_convolution_role: Pass.Plan.Resource?] = [.scene: .texture(scene), .spread: .texture(spread, version: version)]
        return Pass.Plan(imaging_convolution_plan, self, reading: reading, writing: [.picture: .texture(picture)], library: .imaging)
    }
}
