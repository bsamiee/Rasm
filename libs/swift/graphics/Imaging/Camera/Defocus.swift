public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_defocus {
    public func plan(
        of scene: any MTLTexture, following fields: Data = Data(), over pictures: [any MTLTexture] = [], reading measures: [imaging_defocus_role: any MTLTexture] = [:], into picture: any MTLTexture
    ) -> Pass.Plan {
        let followed = pictures.enumerated().compactMap { index, texture in imaging_defocus_role(rawValue: imaging_defocus_role.followed.rawValue + UInt32(index)).map { role in (role, texture) } }
        let reading = measures.merging(followed) { stated, _ in stated }.merging([.scene: scene]) { _, light in light }
        return plan(reading: reading.mapValues { texture in .texture(texture) }, following: fields, writing: [.picture: .texture(picture)])
    }

    public func plan(
        size: SIMD2<Int>? = nil, reading: [imaging_defocus_role: Pass.Plan.Resource?], following fields: Data = Data(), halved halvings: Int = 0, from origin: shading_kernel_origin = .init(),
        in whole: shading_kernel_origin = .init(), writing: [imaging_defocus_role: Pass.Plan.Resource] = [:], making: Set<imaging_defocus_role> = []
    ) -> Pass.Plan {
        Self.plan(size: size, reading: reading, following: fields, writing: writing, making: making) { chain in
            unsafe imaging_defocus_shot(fields: chain, defocus: self, shapes: .init(), halvings: UInt32(clamping: halvings), origin: origin, whole: whole)
        }
    }

    public func plan(of shapes: imaging_defocus_shapes, through opening: (any MTLTexture)? = nil, into sheet: any MTLTexture) -> Pass.Plan {
        Self.plan(reading: [.aperture: opening.map { opening in .texture(opening) }], following: Data(), writing: [.shapes: .texture(sheet)]) { chain in
            unsafe imaging_defocus_shot(fields: chain, defocus: self, shapes: shapes, halvings: 0, origin: .init(), whole: .init())
        }
    }

    @safe private static func plan(
        size: SIMD2<Int>? = nil, reading: [imaging_defocus_role: Pass.Plan.Resource?], following fields: Data, writing: [imaging_defocus_role: Pass.Plan.Resource],
        making: Set<imaging_defocus_role> = [], stating shot: @escaping @Sendable (UnsafeRawPointer?) -> imaging_defocus_shot
    ) -> Pass.Plan {
        Pass.Plan(size: size, reading: reading, writing: writing, making: making, library: .imaging) { request, storage, size, refusal in
            unsafe fields.withUnsafeBytes { chain in
                unsafe withUnsafePointer(to: shot(chain.isEmpty ? nil : chain.baseAddress)) { shot in unsafe imaging_defocus_plan(shot, request, storage, size, refusal) }
            }
        }
    }
}
