public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_density_picture {
    public func plan(
        coloring colors: any MTLTexture, glow: (any MTLTexture)? = nil, following fields: Data = Data(), over pictures: [any MTLTexture] = [], on canvas: imaging_canvas = .pixels,
        into shown: any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        let reading = try imaging_density_role.followed.resources(following: pictures, beside: [.colors: colors, .glow: glow])
        return unsafe Pass.Plan(imaging_density_plan, reading: reading, writing: [.shown: .texture(shown)], library: .imaging) { arena in
            unsafe imaging_density(picture: self, canvas: canvas, fields: arena.chain(fields))
        }
    }
}

extension imaging_canvas {
    public func plan(
        drawing field: Field, holding texel: field_texel = .lanes, lane: field_lane = .x, window: SIMD4<Float> = .zero, across: shading_texture_wrap = .clamp, down: shading_texture_wrap = .clamp,
        into picture: any MTLTexture, made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let (record, pictures) = try field.chain(on: self, over: picture, made: made)
        try RenderingError.require(!record.readsContent, .requiredInput)
        let (reading, levels) = (try imaging_field_role.followed.resources(following: pictures), UInt32(picture.mipmapLevelCount))
        return unsafe Pass.Plan(imaging_field_plan, reading: reading, writing: [.picture: .texture(picture)], library: .imaging) { arena in
            unsafe imaging_field_picture(
                canvas: self, window: window, across: across, down: down, holds: texel, lane: lane, levels: levels, fields: UnsafeRawPointer(arena.copy(record.chain)))
        }
    }
}
