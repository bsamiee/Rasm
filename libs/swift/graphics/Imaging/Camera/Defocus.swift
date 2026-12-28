public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_defocus {
    public func plan(
        of scene: any MTLTexture, following fields: Data = Data(), over pictures: [any MTLTexture] = [], reading measures: [imaging_defocus_role: any MTLTexture] = [:], into picture: any MTLTexture
    ) -> Pass.Plan { plan(of: scene, following: fields, over: pictures, reading: measures, into: [.picture: picture]) }

    public func plan(
        of scene: any MTLTexture, following fields: Data = Data(), over pictures: [any MTLTexture] = [], reading measures: [imaging_defocus_role: any MTLTexture] = [:], halved halvings: Int = 0,
        from origin: metal_grid_origin = .init(), in whole: metal_grid_origin = .init(), into results: [imaging_defocus_role: any MTLTexture]
    ) -> Pass.Plan {
        let followed = pictures.enumerated().compactMap { index, texture in imaging_defocus_role(rawValue: imaging_defocus_role.followed.rawValue + UInt32(index)).map { role in (role, texture) } }
        return Self.plan(over: scene, reading: measures.merging(followed) { stated, _ in stated }.merging([.scene: scene]) { _, light in light }, following: fields, into: results) { chain in
            unsafe imaging_defocus_shot(fields: chain, defocus: self, shapes: .init(), halvings: UInt32(clamping: halvings), origin: origin, whole: whole)
        }
    }

    public func plan(of shapes: imaging_defocus_shapes, through opening: (any MTLTexture)? = nil, into sheet: any MTLTexture) -> Pass.Plan {
        let bound: [imaging_defocus_role: (any MTLTexture)?] = [.aperture: opening]
        return Self.plan(over: sheet, reading: bound.compactMapValues(\.self), following: Data(), into: [.shapes: sheet]) { chain in
            unsafe imaging_defocus_shot(fields: chain, defocus: self, shapes: shapes, halvings: 0, origin: .init(), whole: .init())
        }
    }

    @safe private static func plan(
        over picture: any MTLTexture, reading bound: [imaging_defocus_role: any MTLTexture], following fields: Data, into results: [imaging_defocus_role: any MTLTexture],
        stating shot: @escaping @Sendable (UnsafeRawPointer?) -> imaging_defocus_shot
    ) -> Pass.Plan {
        Pass.Plan(size: SIMD2(picture.width, picture.height), reading: bound.mapValues { texture in .texture(texture) }, writing: results.mapValues { texture in .texture(texture) }, library: .imaging)
        { request, storage, size, refusal in
            unsafe fields.withUnsafeBytes { chain in
                unsafe withUnsafePointer(to: shot(chain.isEmpty ? nil : chain.baseAddress)) { shot in unsafe imaging_defocus_plan(shot, request, storage, size, refusal) }
            }
        }
    }
}
