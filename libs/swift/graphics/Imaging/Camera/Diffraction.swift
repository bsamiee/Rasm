public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_diffraction {
    public var view: imaging_diffraction_view { withUnsafePointer(to: self) { star in unsafe imaging_diffraction_viewed(star) } }

    public func rows(for view: imaging_diffraction_view, within reach: Float, share: Float = 1) -> [SIMD4<Float>] {
        withUnsafePointer(to: self) { star in
            withUnsafePointer(to: view) { view in
                let capacity = unsafe imaging_diffraction_rows_write(star, view, reach, share, nil, 0)
                return unsafe [SIMD4<Float>](unsafeUninitializedCapacity: capacity) { rows, count in
                    count = unsafe imaging_diffraction_rows_write(star, view, reach, share, rows.baseAddress, rows.count)
                }
            }
        }
    }

    public func plan(
        through opening: (any MTLTexture)? = nil, pupil: (any MTLTexture)? = nil, into picture: any MTLTexture, reaching reach: (any MTLTexture)? = nil, making made: Set<imaging_diffraction_role> = []
    ) -> Pass.Plan { Pass.Plan(unsafe imaging_diffraction_plan, self, size: picture.extent, sampling: [.aperture: opening, .pupil: pupil], writing: [.picture: picture, .reach: reach], making: made) }
}

extension imaging_convolution {
    public func plan(of scene: any MTLTexture, spread: any MTLTexture, version: UInt64? = nil, into picture: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_convolution_role: Pass.Plan.Resource?] = [.scene: .texture(scene), .spread: .texture(spread, version: version)]
        return Pass.Plan(unsafe imaging_convolution_plan, self, reading: reading, writing: [.picture: .texture(picture)], library: .imaging)
    }
}
