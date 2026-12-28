public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_density_picture {
    public func plan(
        coloring colors: any MTLTexture, glow: (any MTLTexture)? = nil, following fields: Data = Data(), over pictures: [any MTLTexture] = [], on canvas: imaging_canvas = .pixels,
        into shown: any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        let reading = try imaging_density_role.followed.resources(following: pictures, beside: [.colors: colors, .glow: glow])
        return Pass.Plan(reading: reading, writing: [.shown: .texture(shown)], library: .imaging) { request, storage, size, refusal in
            unsafe fields.withUnsafeBytes { chain in
                unsafe withUnsafePointer(to: imaging_density(picture: self, canvas: canvas, fields: chain.isEmpty ? nil : chain.baseAddress)) { density in
                    unsafe imaging_density_plan(density, request, storage, size, refusal)
                }
            }
        }
    }
}
