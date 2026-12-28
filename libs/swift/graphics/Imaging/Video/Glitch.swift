public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Glitch {
    public func plan(
        of picture: any MTLTexture, holding pixels: metal_pixel_encoding, following motion: (any MTLTexture)? = nil, driven fields: Data = Data(), over pictures: [any MTLTexture] = [], into torn: any MTLTexture,
        moves: (any MTLTexture)? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let written: [imaging_glitch_role: (any MTLTexture)?] = [.torn: torn, .moves: moves]
        return Pass.Plan(
            reading: try imaging_glitch_role.followed.resources(following: pictures, beside: [.picture: picture, .motion: motion]),
            writing: written.compactMapValues(\.self).mapValues { .texture($0) }, library: .imaging
        ) { request, storage, size, refusal in
            unsafe fields.withUnsafeBytes { chain in
                unsafe withUnsafePointer(to: imaging_glitch(glitch: self, fields: chain.isEmpty ? nil : chain.baseAddress, pixels: pixels)) { asked in unsafe imaging_glitch_plan(asked, request, storage, size, refusal) }
            }
        }
    }
}
