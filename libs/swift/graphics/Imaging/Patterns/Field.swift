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
        return Pass.Plan(reading: reading, writing: [.shown: .texture(shown)], library: .imaging) { request, storage, size, refusal in
            unsafe fields.withUnsafeBytes { chain in
                unsafe withUnsafePointer(to: imaging_density(picture: self, canvas: canvas, fields: chain.isEmpty ? nil : chain.baseAddress)) { density in
                    unsafe imaging_density_plan(density, request, storage, size, refusal)
                }
            }
        }
    }
}

extension imaging_canvas {
    public func plan(
        drawing field: Field, holding texel: field_texel = .lanes, lane: field_lane = .x, window: SIMD4<Float> = .zero, across: metal_wrap_mode_code = .clamp, down: metal_wrap_mode_code = .clamp,
        into picture: any MTLTexture, made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let (record, pictures) = try field.chain(on: self, over: picture, made: made)
        try RenderingError.require(!record.readsContent, .requiredInput)
        let (reading, levels) = (try imaging_field_role.followed.resources(following: pictures), UInt32(picture.mipmapLevelCount))
        return Pass.Plan(reading: reading, writing: [.picture: .texture(picture)], library: .imaging) { request, storage, size, refusal in
            unsafe record.chain.withUnsafeBytes { chain in
                let drawn = unsafe imaging_field_picture(
                    canvas: self, window: window, across: across, down: down, holds: texel, lane: lane, levels: levels, fields: chain.baseAddress.unsafelyUnwrapped)
                return unsafe withUnsafePointer(to: drawn) { drawn in unsafe imaging_field_plan(drawn, request, storage, size, refusal) }
            }
        }
    }
}
