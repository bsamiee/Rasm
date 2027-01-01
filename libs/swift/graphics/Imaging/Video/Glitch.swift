public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_glitch_settings {
    public func plan(
        of picture: any MTLTexture, holding pixels: shading_color_pixel, following motion: (any MTLTexture)? = nil, varying members: [FieldMember<Self>], into torn: (any MTLTexture)? = nil,
        moves: (any MTLTexture)? = nil, making: Set<imaging_glitch_role> = [],
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let canvas = imaging_canvas(extent: .zero, time: blocks.time, shutter: 0)
        let (record, fields, pictures) = try canvas.following(self, members, over: picture, made: made)
        return try record.plan(of: picture, holding: pixels, following: motion, driven: fields, over: pictures, into: torn, moves: moves, making: making)
    }

    public func plan(
        of picture: any MTLTexture, holding pixels: shading_color_pixel, following motion: (any MTLTexture)? = nil, driven fields: Data = Data(), over pictures: [any MTLTexture] = [],
        into torn: (any MTLTexture)? = nil, moves: (any MTLTexture)? = nil, making: Set<imaging_glitch_role> = []
    ) throws(RenderingError) -> Pass.Plan {
        let reading = try imaging_glitch_role.followed.resources(following: pictures, beside: [.picture: picture, .motion: motion])
        let writing = [imaging_glitch_role.torn: torn, .moves: moves].resources
        return unsafe Pass.Plan(imaging_glitch_plan, size: picture.extent, reading: reading, writing: writing, making: making, library: .imaging) { arena in
            unsafe imaging_glitch(glitch: self, fields: arena.chain(fields), pixels: pixels)
        }
    }
}
