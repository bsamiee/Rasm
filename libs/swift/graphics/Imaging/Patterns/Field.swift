public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [any MTLTexture] {
    fileprivate func followed<Role: RawRepresentable<UInt32> & Hashable>(from first: Role, beside own: [Role: (any MTLTexture)?]) -> [Role: Pass.Plan.Resource?] {
        let roles = enumerated().compactMap { index, texture in Role(rawValue: first.rawValue + UInt32(index)).map { role in (role, texture) } }
        return own.compactMapValues(\.self).merging(roles) { own, _ in own }.mapValues { texture in .texture(texture) }
    }
}

extension imaging_density_picture {
    public func plan(
        coloring colors: any MTLTexture, glow: (any MTLTexture)? = nil, following fields: Data = Data(), over pictures: [any MTLTexture] = [], on canvas: imaging_canvas = .pixels,
        into shown: any MTLTexture
    ) -> Pass.Plan {
        Pass.Plan(reading: pictures.followed(from: imaging_density_role.followed, beside: [.colors: colors, .glow: glow]), writing: [.shown: .texture(shown)], library: .imaging) {
            request, storage, size, refusal in
            unsafe fields.withUnsafeBytes { chain in
                unsafe withUnsafePointer(to: imaging_density(picture: self, canvas: canvas, fields: chain.isEmpty ? nil : chain.baseAddress)) { density in
                    unsafe imaging_density_plan(density, request, storage, size, refusal)
                }
            }
        }
    }
}

extension imaging_ornament_picture {
    public func plan(
        laying courses: imaging_courses, coloring colors: any MTLTexture, following fields: Data = Data(), over pictures: [any MTLTexture] = [], on canvas: imaging_canvas = .pixels,
        into shown: any MTLTexture
    ) -> Pass.Plan {
        Pass.Plan(reading: pictures.followed(from: imaging_ornament_role.followed, beside: [.colors: colors]), writing: [.shown: .texture(shown)], library: .imaging) {
            request, storage, size, refusal in
            unsafe fields.withUnsafeBytes { chain in
                unsafe withUnsafePointer(to: courses) { courses in
                    unsafe withUnsafePointer(to: imaging_ornament(picture: self, canvas: canvas, design: nil, courses: courses, fields: chain.isEmpty ? nil : chain.baseAddress)) { ornament in
                        unsafe imaging_ornament_plan(ornament, request, storage, size, refusal)
                    }
                }
            }
        }
    }
}

extension Signal_color: ImageKernel {
    public static let function = "signal_color"

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}
