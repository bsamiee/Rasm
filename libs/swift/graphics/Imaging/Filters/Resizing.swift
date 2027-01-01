public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_resizing {
    public init(
        holding pixels: shading_color_pixel?, region: shading_sample_region = .init(), orientation: imaging_orientation = .up, shrinking: imaging_resampling = .mitchell,
        growing: imaging_resampling? = nil, across: shading_texture_wrap = .clamp, down: shading_texture_wrap = .clamp
    ) {
        self.init(
            columns: 0, rows: 0, region: region, origin: .init(), whole: .init(), shrinking: shrinking, growing: growing ?? shrinking, across: across, down: down, pixels: pixels ?? .init(),
            numbers: pixels == nil ? 1 : 0, orientation: orientation)
    }

    public func source(for window: PictureWindows.Window, in whole: shading_kernel_origin, from size: SIMD2<Int>) throws(RenderingError) -> (region: MTLRegion, resizing: Self) {
        let drawn = window.drawn
        let bounds = SIMD2(Int(whole.x), Int(whole.y)) &- window.size
        try RenderingError.require(size.min() > 0 && size.max() <= Int(Int32.max) && window.size.min() > 0 && drawn.origin.x <= bounds.x && drawn.origin.y <= bounds.y, .region)
        let full = region.left == 0 && region.top == 0 && region.right == 0 && region.bottom == 0
        try RenderingError.require(full || region.left < region.right && region.top < region.bottom, .region)
        var part = self
        (part.columns, part.rows, part.origin, part.whole) = (UInt32(size.x), UInt32(size.y), window.origin, whole)
        let source = unsafe imaging_resizing_source(&part, UInt32(window.size.x), UInt32(window.size.y))
        try RenderingError.require(Int(region.left) - Int(source.left) >= Int(Int32.min) && Int(region.top) - Int(source.top) >= Int(Int32.min), .region)
        let crop = imaging_resizing_over(part, source)
        return (MTLRegionMake2D(Int(source.left), Int(source.top), Int(crop.columns), Int(crop.rows)), crop)
    }

    public func plan(of picture: any MTLTexture, into resized: any MTLTexture) -> Pass.Plan {
        var record = self
        (record.columns, record.rows) = (UInt32(picture.width), UInt32(picture.height))
        return Pass.Plan(unsafe imaging_resizing_plan, record, size: resized.extent, sampling: [imaging_resizing_role.picture: picture], writing: [.resized: resized])
    }
}
