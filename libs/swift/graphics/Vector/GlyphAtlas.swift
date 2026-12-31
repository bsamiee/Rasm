public import CoreGraphics
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import VectorLayout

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
        let bounds = SIMD2(Int(tile.x), Int(tile.y))
        let (height, overflow) = high.multipliedReportingOverflow(by: bounds.y)
        try RenderingError.require(!overflow, .parameters)
        let extent = SIMD2(wide * bounds.x, height)
        try RenderingError.require(extent.max() <= device.maximumTexture2DExtent, .capacity(extent.max(), limit: device.maximumTexture2DExtent))
        let texture = try device.texture(.plane(.rgba16Float, over: extent), label: "GlyphAtlas")
        let atlas = vector_distance_atlas(tile: SIMD2(UInt32(tile.x), UInt32(tile.y)), columns: UInt32(wide), reach: distanceRange)
        return try RecordArena.with { arena throws(RenderingError) in
            let paths = try unsafe outlines.map { outline throws(RenderingError) in try unsafe VectorPath.lent([outline.path], by: arena) }
            func write(_ index: Int, into storage: UnsafeMutableRawPointer?, _ size: Int) throws(RenderingError) -> (size: Int, frame: SIMD4<Float>) {
                let outline = outlines[index]
                var frame = SIMD4<Float>.zero
                let written = try unsafe RenderingError.written { refusal in
                    unsafe withUnsafePointer(to: paths[index]) { letter in
                        withUnsafePointer(to: atlas) { atlas in unsafe vector_outline_tree_write(letter, atlas, outline.cubicTolerance, acos(outline.cornerCosine), &frame, storage, size, refusal) }
                    }
                }
                return (size: written, frame: frame)
            }
            let lengths = try outlines.indices.map { index throws(RenderingError) in try write(index, into: nil, 0).size }
            let alignment = MemoryLayout<field_tree>.alignment
            var total = 0
            let firsts = try lengths.map { size throws(RenderingError) in
                try RenderingError.require(total <= Int.max - alignment, .parameters)
                let start = RecordArena.aligned(total, alignment: alignment)
                try RenderingError.require(size > 0 && size <= Int.max - start, .parameters)
                total = start + size
                return try UInt32(rows: start)
            }
            try RenderingError.require(total <= device.maxBufferLength, .capacity(total, limit: device.maxBufferLength))
            let trees = try device.buffer(of: UInt8.self, count: total, options: .storageModeShared, label: "GlyphTrees")
            let frames = try outlines.indices.map { index throws(RenderingError) in
                let result = try unsafe write(index, into: trees.contents().advanced(by: Int(firsts[index])), lengths[index])
                try RenderingError.require(result.size == lengths[index], .unavailable(.plan))
                let frame = SIMD4<Double>(result.frame)
                return CGRect(x: frame.x, y: frame.y, width: frame.z, height: frame.w)
            }
            let starts = try device.buffer(copying: firsts.span, label: "GlyphTreeOffsets")
            let pass = Pass(
                "vector_multichannel_distance", bindings: Pass.bindings([texture], buffers: [.buffer(trees), .buffer(starts), .value(atlas)]), library: .bundle(VectorScene.shaders),
                grid: .threads(MTLSize(width: bounds.x, height: bounds.y, depth: outlines.count)))
            return (Self(texture: texture, tile: bounds, columns: wide, frames: frames, distanceRange: distanceRange), pass)
        }
    }
}
