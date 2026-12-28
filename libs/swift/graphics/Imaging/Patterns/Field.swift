public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_density_picture {
    public func passes(coloring colors: ImageColorTable, glow: ImageColorTable? = nil, cover: (any MTLTexture)? = nil, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let sources = [matter.noise.scale_x, matter.noise.scale_y] + (matter.bend_reach == 0 ? [] : [matter.bend.scale_x, matter.bend.scale_y])
        let parameters = [
            paint.extinction.x, paint.extinction.y, paint.extinction.z, paint.shadow, paint.level, matter.bend_reach, matter.contrast, matter.bank, matter.threshold_offset, matter.lean.x,
            matter.lean.y, sun.x, sun.y, sun.z, self.cover.value, self.cover.least
        ]
        try RenderingError.require(
            colors.texture.height == 1 && glow?.texture.height ?? 1 == 1 && sources.allSatisfy { $0.isFinite && $0 > 0 } && parameters.allSatisfy(\.isFinite) && matter.contrast >= 0
                && [paint.absorbed, paint.lit, paint.risen].allSatisfy((0...1).contains) && matter.bank >= 0, .parameters)
        return [try ImageGPU.pass(self, function: "imaging_density", into: target, attaching: [(\.paint.colors, colors.texture), (\.paint.glow, glow?.texture), (\.cover.coverage, cover)])]
    }
}

extension imaging_ornament_picture: ImageKernel {
    public static let function = "imaging_ornament"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(strap.width.isFinite && strap.width >= 0 && (0...1).contains(kinds) && (0...1).contains(spread), .parameters)
    }

    public func passes(coloring palette: ImageColorTable, laying rows: Data, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(palette.texture.height == 1 && palette.count == 3 && rows.count >= MemoryLayout<shading_ornament_rows>.size, .parameters)
        return [try ImageGPU.pass(self, into: target, sampling: [palette.texture], buffers: [.bytes(Array(rows))])]
    }
}

extension Signal_color: ImageKernel {
    public static let function = "signal_color"

    public func passes(into target: any MTLTexture) throws(RenderingError) -> [Pass] { [try ImageGPU.pass(self, into: target)] }
}
