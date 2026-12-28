public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_iris_closing: NativeRecord {}

extension imaging_defocus: NativeRecord {
    public func plan(
        of scene: any MTLTexture, following fields: Data = Data(), over pictures: [any MTLTexture] = [], reading measures: [imaging_defocus_role: any MTLTexture] = [:], into picture: any MTLTexture
    ) -> Pass.Plan {
        let followed = pictures.enumerated().compactMap { index, texture in
            imaging_defocus_role(rawValue: imaging_defocus_role.followed.rawValue + UInt32(index)).map { role in (role, texture) }
        }
        return plan(reading: measures.merging(followed) { stated, _ in stated }.merging([.scene: scene]) { _, light in light }, following: fields, writing: .picture, into: picture)
    }

    public func plan(of shapes: imaging_defocus_shapes, through opening: (any MTLTexture)? = nil, into sheet: any MTLTexture) -> Pass.Plan {
        plan(reading: [.aperture: opening].compactMapValues(\.self), drawing: shapes, writing: .shapes, into: sheet)
    }

    private func plan(
        reading bound: [imaging_defocus_role: any MTLTexture], following fields: Data = Data(), drawing shapes: imaging_defocus_shapes = .init(), writing role: imaging_defocus_role,
        into picture: any MTLTexture
    ) -> Pass.Plan {
        Pass.Plan(reading: bound.mapValues { texture in .texture(texture) }, writing: [role: .texture(picture)], library: .imaging) { request, storage, size, refusal in
            unsafe fields.withUnsafeBytes { chain in
                unsafe withUnsafePointer(to: imaging_defocus_shot(fields: chain.isEmpty ? nil : chain.baseAddress, defocus: self, shapes: shapes)) { shot in
                    unsafe imaging_defocus_plan(shot, request, storage, size, refusal)
                }
            }
        }
    }
}
