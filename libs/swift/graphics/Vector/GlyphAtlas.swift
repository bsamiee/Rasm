internal import Algorithms
public import CoreGraphics
internal import Darwin
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SchedulingLayout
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
        let atlas = vector_distance_atlas(tile: SIMD2<UInt32>(truncatingIfNeeded: tile), columns: UInt32(wide), reach: distanceRange)
        let arena = RecordArena()
        defer { withExtendedLifetime(arena) {} }
        func write(_ outline: GlyphOutline, into storage: UnsafeMutableRawPointer?, _ size: Int) throws(RenderingError) -> (size: Int, frame: SIMD4<Float>) {
            var (refusal, frame) = unsafe (scheduling_refusal(), SIMD4<Float>.zero)
            let written = unsafe withUnsafePointer(to: VectorPath.lent([outline.path], by: arena)) { letter in
                withUnsafePointer(to: atlas) { atlas in unsafe vector_outline_tree_write(letter, atlas, outline.cubicTolerance, acos(outline.cornerCosine), &frame, storage, size, &refusal) }
            }
            switch written {
            case 0: throw unsafe RenderingError(refusal)
            default: return (size: written, frame: frame)
            }
        }
        let placed = try outlines.map { outline throws(RenderingError) in try write(outline, into: nil, 0) }
        let lengths = placed.map(\.size)
        let offsets = lengths.reductions(0) { offset, length in offset + length }
        let written = offsets.last ?? 0
        try RenderingError.require(written <= Int(UInt32.max), .capacity(written, limit: Int(UInt32.max)))
        let trees = try device.buffer(of: UInt8.self, count: written, options: .storageModeShared, label: "GlyphTrees")
        _ = try zip(outlines, zip(offsets, lengths)).map { outline, place throws(RenderingError) in try unsafe write(outline, into: trees.contents().advanced(by: place.0), place.1) }
        let sheet = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: wide * bounds.x, height: high * bounds.y, mipmapped: false)
        (sheet.storageMode, sheet.usage) = (.private, [.shaderRead, .shaderWrite])
        let texture = try device.texture(sheet, label: "GlyphAtlas")
        let firsts = offsets.dropLast().map { offset in UInt32(offset) }
        let starts = try device.buffer(copying: firsts.span, label: "GlyphTreeOffsets")
        let pass = Pass(
            "vector_multichannel_distance", bindings: Pass.bindings([texture], buffers: [.buffer(trees), .buffer(starts), .value(atlas)]), library: .bundle(VectorScene.shaders),
            grid: .threads(MTLSize(width: bounds.x, height: bounds.y, depth: outlines.count)))
        let frames = placed.map { entry -> CGRect in
            let frame = SIMD4<Double>(entry.frame)
            return CGRect(x: frame.x, y: frame.y, width: frame.z, height: frame.w)
        }
        return (Self(texture: texture, tile: bounds, columns: wide, frames: frames, distanceRange: distanceRange), pass)
    }
}
