public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_defocus {
    public func plan(
        of scene: any MTLTexture, following fields: Data = Data(), over pictures: [any MTLTexture] = [], reading measures: [imaging_defocus_role: any MTLTexture] = [:], into picture: any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        let first = imaging_defocus_role.followed
        let followed = try first.numbering(pictures, limit: UInt64.bitWidth - Int(first.rawValue))
        let reading = measures.merging(followed) { stated, _ in stated }.merging([.scene: scene]) { _, light in light }
        return plan(reading: reading.resources, following: fields, writing: [.picture: .texture(picture)])
    }

    public func plan(
        size: SIMD2<Int>? = nil, reading: [imaging_defocus_role: Pass.Plan.Resource?], following fields: Data = Data(), halved halvings: Int = 0, from origin: shading_kernel_origin = .init(),
        in whole: shading_kernel_origin = .init(), shapes: imaging_defocus_shapes = .init(), writing: [imaging_defocus_role: Pass.Plan.Resource] = [:], making: Set<imaging_defocus_role> = []
    ) -> Pass.Plan {
        unsafe Pass.Plan(imaging_defocus_plan, size: size, reading: reading, writing: writing, making: making, library: .imaging) { arena in
            unsafe imaging_defocus_shot(fields: arena.chain(fields), defocus: self, shapes: shapes, halvings: UInt32(clamping: halvings), origin: origin, whole: whole)
        }
    }

    public func plan(of shapes: imaging_defocus_shapes, through opening: (any MTLTexture)? = nil, into sheet: any MTLTexture) -> Pass.Plan {
        plan(reading: [.aperture: opening.map { .texture($0) }], shapes: shapes, writing: [.shapes: .texture(sheet)])
    }
}
