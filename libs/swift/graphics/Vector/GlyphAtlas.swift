internal import Concurrency
public import CoreGraphics
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import OrderedCollections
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

    public static func build(
        _ outlines: some Collection<GlyphOutline>, tile: SIMD2<UInt16>, columns: UInt16, distanceRange: Float, on device: any MTLDevice
    ) throws(RenderingError) -> (atlas: Self, pass: Pass) {
        try RenderingError.checkCancellation()
        let count = outlines.count
        let margin = 2 * (ceil(distanceRange) + 1)
        try RenderingError.require(count > 0 && columns > 0 && distanceRange > 0 && Float(tile.min()) > margin, .parameters)
        let wide = min(Int(columns), count)
        let high = (count - 1) / wide + 1
        let bounds = SIMD2(Int(tile.x), Int(tile.y))
        let (height, overflow) = high.multipliedReportingOverflow(by: bounds.y)
        try RenderingError.require(!overflow, .parameters)
        let texture = try device.texture(.plane(.rgba16Float, over: SIMD2(wide * bounds.x, height)), label: "GlyphAtlas")
        var atlas = vector_distance_atlas(tile: SIMD2(UInt32(tile.x), UInt32(tile.y)), columns: UInt32(wide), reach: distanceRange)
        func write(_ outline: GlyphOutline, into storage: UnsafeMutableRawBufferPointer? = nil) throws(RenderingError) -> (size: Int, frame: SIMD4<Float>) {
            try RenderingError.checkCancellation()
            var frame = SIMD4<Float>.zero
            let written = try unsafe outline.path.withPaths { letter throws(RenderingError) in
                try unsafe RenderingError.written { refusal in
                    unsafe vector_outline_tree_write(&letter, &atlas, outline.cubicTolerance, acos(outline.cornerCosine), &frame, storage?.baseAddress, storage?.count ?? 0, refusal)
                }
            }
            return (written, frame)
        }

        var unique: OrderedSet<GlyphOutline> = []
        let slots = outlines.map { outline in unique.append(outline).index }
        let alignment = MemoryLayout<field_tree>.alignment
        var total = 0
        let blocks = try unique.map { outline throws(RenderingError) in
            let start = try UInt32(rows: RecordArena.aligned(total, alignment: alignment))
            let size = try write(outline).size
            try RenderingError.require(size > 0 && size <= Int.max - Int(start) - alignment, .parameters)
            total = Int(start) + size
            return (start: start, size: size)
        }
        let trees = try device.buffer(of: UInt8.self, count: total, options: .storageModeShared, label: "GlyphTrees")
        let frames = try zip(unique, blocks).map { outline, block throws(RenderingError) in
            let result = try unsafe trees.withMutableBytes(offset: Int(block.start), length: block.size) { region throws(RenderingError) in
                try region.withUnsafeMutableBytes { bytes throws(RenderingError) in try unsafe write(outline, into: bytes) }
            }
            try RenderingError.require(result.size == block.size && result.frame.isFinite && result.frame.highHalf.min() > 0, .unavailable(.plan))
            let frame = SIMD4<Double>(result.frame)
            return CGRect(x: frame.x, y: frame.y, width: frame.z, height: frame.w)
        }
        let starts = try device.buffer(packing: slots.lazy.map { index in blocks[index].start }, label: "GlyphTreeOffsets")
        let pass = Pass(
            "vector_multichannel_distance", bindings: Pass.bindings([texture], buffers: [.buffer(trees), .buffer(starts), .value(atlas)]), library: .bundle(VectorScene.shaders),
            grid: .threads(MTLSize(width: bounds.x, height: bounds.y, depth: count)))
        let placed = frames.count == count ? frames : slots.map { index in frames[index] }
        return (Self(texture: texture, tile: bounds, columns: wide, frames: placed, distanceRange: distanceRange), pass)
    }
}
