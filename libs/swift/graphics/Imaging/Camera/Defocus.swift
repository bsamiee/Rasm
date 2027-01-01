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
        var reading = try imaging_defocus_role.followed.resources(following: pictures, beside: measures)
        reading[.scene] = .texture(scene)
        return plan(reading: reading, following: fields, writing: [.picture: .texture(picture)])
    }

    public func plan(
        of scene: any MTLTexture, varying members: [FieldMember<Self>], reading measures: [imaging_defocus_role: any MTLTexture] = [:], into picture: any MTLTexture,
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let conditions = FieldConditions(extent: SIMD2(Float(scene.width), Float(scene.height)), time: Double(time), content: .texture(scene, holds: .color))
        let lowered = try AuthoredRecord(self, members).lowered(under: conditions)
        let record = unsafe lowered.bytes.bytes.unsafeLoadUnaligned(as: Self.self)
        let pictures = try lowered.pictures.map { source throws(RenderingError) in try source.texture(on: picture.device, made: made) }
        return try record.plan(of: scene, following: lowered.chain, over: pictures, reading: measures, into: picture)
    }

    public func plan(
        size: SIMD2<Int>? = nil, reading: [imaging_defocus_role: Pass.Plan.Resource?], following fields: Data = Data(), halved halvings: Int = 0, from origin: shading_kernel_origin = .init(),
        in whole: shading_kernel_origin = .init(), shapes: imaging_defocus_shapes = .init(), writing: [imaging_defocus_role: Pass.Plan.Resource] = [:], making: Set<imaging_defocus_role> = []
    ) -> Pass.Plan {
        Pass.Plan(size: size, reading: reading, writing: writing, making: making, library: .imaging) { request, storage, bytes, refusal in
            unsafe fields.withUnsafeBytes { chain in
                var shot = unsafe imaging_defocus_shot(
                    fields: chain.isEmpty ? nil : chain.baseAddress, defocus: self, shapes: shapes, halvings: UInt32(clamping: halvings), origin: origin, whole: whole)
                return unsafe imaging_defocus_plan(&shot, request, storage, bytes, refusal)
            }
        }
    }

    public func plan(of shapes: imaging_defocus_shapes, through opening: (any MTLTexture)? = nil, into sheet: any MTLTexture) -> Pass.Plan {
        plan(reading: [.aperture: opening.map { .texture($0) }], shapes: shapes, writing: [.shapes: .texture(sheet)])
    }
}
