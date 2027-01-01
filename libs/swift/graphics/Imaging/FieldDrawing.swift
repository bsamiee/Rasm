internal import Encoding
public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_density_picture {
    public func plan(
        coloring colors: any MTLTexture, glow: (any MTLTexture)? = nil, varying members: [FieldMember<Self>], on canvas: imaging_canvas = .pixels, into shown: any MTLTexture,
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let (record, fields, pictures) = try canvas.following(self, members, over: shown, made: made)
        return try record.plan(coloring: colors, glow: glow, following: fields, over: pictures, on: canvas, into: shown)
    }

    public func plan(
        coloring colors: any MTLTexture, glow: (any MTLTexture)? = nil, following fields: Data = Data(), over pictures: [any MTLTexture] = [], on canvas: imaging_canvas = .pixels,
        into shown: any MTLTexture
    ) throws(RenderingError) -> Pass.Plan {
        let length = fields.bytes.loadUnaligned(fromByteOffset: MemoryLayout<field_chain_header>.offset(of: \.bytes), as: UInt32.self).map(Int.init) ?? 0
        try RenderingError.require(fields.isEmpty || length >= MemoryLayout<field_chain_header>.size && length <= fields.count, .malformed, stating: "The field chain does not fit its storage")
        let reading = try imaging_density_role.followed.resources(following: pictures, beside: [.colors: colors, .glow: glow])
        return Pass.Plan(reading: reading, writing: [.shown: .texture(shown)], library: .imaging) { request, storage, size, refusal in
            unsafe fields.withUnsafeBytes { bytes in
                var density = unsafe imaging_density(picture: self, canvas: canvas, fields: bytes.isEmpty ? nil : bytes.baseAddress)
                return unsafe imaging_density_plan(&density, request, storage, size, refusal)
            }
        }
    }
}

extension imaging_canvas {
    public func plan(
        drawing field: Field, holding texel: field_texel = .lanes, lane: field_lane = .x, window: SIMD4<Float> = .zero, across: shading_texture_wrap = .clamp, down: shading_texture_wrap = .clamp,
        into picture: any MTLTexture, made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        func length(_ stated: Float, _ pixels: Int, _ fraction: Float) -> Float { stated > 0 ? stated : Float(pixels) / (fraction > 0 ? fraction : 1) }
        let whole = SIMD2(length(extent.x, picture.width, window.z), length(extent.y, picture.height, window.w))
        let canvas = Self(extent: whole, time: time, shutter: shutter)
        let (record, pictures) = try field.chain(on: canvas, over: picture, made: made)
        try RenderingError.require(!record.readsContent, .requiredInput)
        let (reading, levels) = (try imaging_field_role.followed.resources(following: pictures), UInt32(picture.mipmapLevelCount))
        return Pass.Plan(reading: reading, writing: [.picture: .texture(picture)], library: .imaging) { [fields = record.chain] request, storage, size, refusal in
            unsafe fields.withUnsafeBytes { bytes in
                var drawing = unsafe imaging_field_picture(
                    canvas: canvas, window: window, across: across, down: down, holds: texel, lane: lane, levels: levels, fields: bytes.baseAddress.unsafelyUnwrapped)
                return unsafe imaging_field_plan(&drawing, request, storage, size, refusal)
            }
        }
    }
}
