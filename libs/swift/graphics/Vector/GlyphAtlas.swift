internal import Algorithms
public import CoreGraphics
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import VectorLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.private) public struct GlyphAtlas: Sendable {
    public let texture: any MTLTexture
    public let tile: SIMD2<Int>
    public let columns: Int
    public let frames: [CGRect]
    public let distanceRange: Float

    public var glyphCount: Int { frames.count }

    public static func build(_ outlines: [GlyphOutline], tile: SIMD2<UInt16>, columns: UInt16, distanceRange: Float, on device: any MTLDevice) throws(RenderingError) -> (atlas: Self, pass: Pass) {
        let pad = ceil(distanceRange) + 1
        try RenderingError.require(!outlines.isEmpty && columns > 0 && distanceRange.isFinite && distanceRange > 0 && Float(min(tile.x, tile.y)) > 2 * pad, .parameters)
        let wide = min(Int(columns), outlines.count)
        let high = (outlines.count - 1) / wide + 1
        try RenderingError.require(high <= Int(Int32.max) / Int(tile.y), .capacity(high, limit: Int(Int32.max) / Int(tile.y)))
        let bounds = SIMD2(Int(tile.x), Int(tile.y))
        let size = SIMD2<Float>(tile)
        let placed = outlines.map { outline -> (arcs: [vector_arc], frame: CGRect) in
            let arcs = outline.arcs()
            let lower = arcs.reduce(SIMD2<Float>(repeating: .infinity)) { minimum, arc in simd_min(minimum, simd_min(arc.start, arc.end)) }
            let upper = arcs.reduce(SIMD2<Float>(repeating: -.infinity)) { maximum, arc in simd_max(maximum, simd_max(arc.start, arc.end)) }
            let extent = simd_max(upper - lower, SIMD2<Float>(repeating: 1e-6))
            let scale: Float = ((size - 2 * pad) / extent).min()
            let margin: SIMD2<Float> = (size - extent * scale) * 0.5
            let origin: SIMD2<Float> = margin - lower * scale
            let (corner, shown): (SIMD2<Float>, SIMD2<Float>) = (-origin / scale, size / scale)
            func laid(_ point: SIMD2<Float>) -> SIMD2<Float> { origin + scale * point }
            return (
                arcs: arcs.map { arc in vector_arc(start: laid(arc.start), control: laid(arc.control), end: laid(arc.end), placed: arc.placed) },
                frame: CGRect(x: CGFloat(corner.x), y: CGFloat(corner.y), width: CGFloat(shown.x), height: CGFloat(shown.y))
            )
        }
        let lengths = try placed.map { arcs, _ throws(RenderingError) -> Int in
            let length = unsafe vector_outline_tree_size(arcs, UInt32(arcs.count))
            try RenderingError.require(length > 0, .capacity(arcs.count, limit: Int(field_tree_leaf_limit) / 2))
            return length
        }
        let offsets = lengths.reductions(0) { offset, length in offset + length }
        let written = offsets.last ?? 0
        try RenderingError.require(written <= Int(UInt32.max), .capacity(written, limit: Int(UInt32.max)))
        let trees = try device.buffer(of: UInt8.self, count: written, options: .storageModeShared, label: "GlyphTrees")
        zip(placed, offsets).forEach { glyph, offset in unsafe vector_outline_tree_write(glyph.arcs, UInt32(glyph.arcs.count), trees.contents().advanced(by: offset).assumingMemoryBound(to: field_tree.self)) }
        let sheet = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: wide * bounds.x, height: high * bounds.y, mipmapped: false)
        (sheet.storageMode, sheet.usage) = (.private, [.shaderRead, .shaderWrite])
        let texture = try device.texture(sheet, label: "GlyphAtlas")
        let firsts = offsets.dropLast().map { offset in UInt32(offset) }
        let starts = try device.buffer(copying: firsts.span, label: "GlyphTreeOffsets")
        let atlas = vector_distance_atlas(tile: SIMD2<UInt32>(truncatingIfNeeded: tile), columns: UInt32(wide), reach: distanceRange)
        let pass = Pass(
            "vector_multichannel_distance", bindings: Pass.bindings([texture], buffers: [.buffer(trees), .buffer(starts), .value(atlas)]), library: .bundle(VectorScene.shaders),
            grid: .threads(MTLSize(width: bounds.x, height: bounds.y, depth: outlines.count)))
        return (Self(texture: texture, tile: bounds, columns: wide, frames: placed.map(\.frame), distanceRange: distanceRange), pass)
    }
}
