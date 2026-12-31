public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_glitch_settings {
    public func plan(
        of picture: any MTLTexture, holding pixels: shading_color_pixel, following motion: (any MTLTexture)? = nil, driven fields: Data = Data(), over pictures: [any MTLTexture] = [],
        into torn: any MTLTexture, moves: (any MTLTexture)? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let reading = try imaging_glitch_role.followed.resources(following: pictures, beside: [.picture: picture, .motion: motion])
        return unsafe Pass.Plan(imaging_glitch_plan, reading: reading, writing: [imaging_glitch_role.torn: torn, .moves: moves].resources, library: .imaging) { arena in
            unsafe imaging_glitch(glitch: self, fields: arena.chain(fields), pixels: pixels)
        }
    }
}
