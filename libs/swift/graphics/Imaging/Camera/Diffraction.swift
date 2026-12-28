public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_diffraction {
    public var view: imaging_diffraction_view { withUnsafePointer(to: self) { star in unsafe imaging_diffraction_viewed(star) } }

    public func rows(for view: imaging_diffraction_view, within reach: Float, share: Float = 1) -> [SIMD4<Float>] {
        withUnsafePointer(to: self) { star in
            withUnsafePointer(to: view) { view in
                unsafe [SIMD4<Float>](unsafeUninitializedCapacity: Int(view.pointee.profiles * view.pointee.taps + view.pointee.rays)) { rows, count in
                    count = unsafe imaging_diffraction_rows_write(star, view, reach, share, rows.baseAddress, rows.count)
                }
            }
        }
    }

    public func plan(through opening: (any MTLTexture)? = nil, into picture: any MTLTexture, reaching reach: (any MTLTexture)? = nil) -> Pass.Plan {
        let reading: [imaging_diffraction_role: Pass.Plan.Resource?] = [.aperture: opening.map { .texture($0) }]
        let reached: [imaging_diffraction_role: Pass.Plan.Resource] = reach.map { reach in [.reach: .texture(reach)] } ?? [:]
        let writing = reached.merging([.picture: .texture(picture)]) { _, picture in picture }
        return Pass.Plan(unsafe imaging_diffraction_plan, self, reading: reading, writing: writing, library: .imaging)
    }
}

extension imaging_convolution {
    public func plan(of scene: any MTLTexture, spread: any MTLTexture, version: UInt64? = nil, into picture: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_convolution_role: Pass.Plan.Resource?] = [.scene: .texture(scene), .spread: .texture(spread, version: version)]
        return Pass.Plan(unsafe imaging_convolution_plan, self, reading: reading, writing: [.picture: .texture(picture)], library: .imaging)
    }
}
