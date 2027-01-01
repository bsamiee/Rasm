internal import Algorithms
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import CoreImage.CIFilterBuiltins
internal import Encoding
public import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct RasterSnapshot: Equatable, Sendable {
    public enum Patch: Sendable {
        case replace(Data)
        case clear
    }

    public static let tileDimension = 256

    public let pixelWidth: Int
    public let pixelHeight: Int
    public let pixelFormat: MTLPixelFormat
    public let bytesPerPixel: Int
    public let colorSpace: CGColorSpace?
    private let revisionID = UUID()
    private let tiles: [TileCoordinate: Data]

    public init(pixelWidth: Int, pixelHeight: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, colorSpace: CGColorSpace? = nil, tiles: [TileCoordinate: Data] = [:]) throws(RenderingError) {
        let block = pixelFormat.layout.block
        try RenderingError.require(pixelWidth >= 0 && pixelHeight >= 0, .parameters)
        try RenderingError.require(block.width == 1 && block.height == 1 && block.bytes > 0, .parameters)
        let space = colorSpace ?? CGColorSpace(name: pixelFormat.bitmap.map { bitmap in BitmapLayout(bitmap.depth).isFloating } == true ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.sRGB)
        self = try Self(width: pixelWidth, height: pixelHeight, format: pixelFormat, bytesPerPixel: block.bytes, colorSpace: space, tiles: [:]).applying(tiles.mapValues(Patch.replace))
    }

    private init(width: Int, height: Int, format: MTLPixelFormat, bytesPerPixel: Int, colorSpace: CGColorSpace?, tiles: [TileCoordinate: Data]) {
        (pixelWidth, pixelHeight, pixelFormat, self.bytesPerPixel, self.colorSpace, self.tiles) = (width, height, format, bytesPerPixel, colorSpace, tiles)
    }

    public var coordinates: Set<TileCoordinate> { Set(tiles.keys) }

    public func tile(at coordinate: TileCoordinate) -> Data? { tiles[coordinate] }

    public static func == (left: Self, right: Self) -> Bool {
        left.revisionID == right.revisionID
            || (left.pixelWidth == right.pixelWidth && left.pixelHeight == right.pixelHeight && left.pixelFormat == right.pixelFormat && left.colorSpace == right.colorSpace
                && left.tiles == right.tiles)
    }

    private func extent(at level: UInt16) -> (width: Int, height: Int) { (min(pixelWidth, max(1, pixelWidth >> level)), min(pixelHeight, max(1, pixelHeight >> level))) }
    private func holds(_ level: UInt16) -> Bool { Int(level) < MipPyramid.levelCount(width: pixelWidth, height: pixelHeight) }

    private func holding(_ tiles: [TileCoordinate: Data], width: Int? = nil, height: Int? = nil) -> Self {
        Self(width: width ?? pixelWidth, height: height ?? pixelHeight, format: pixelFormat, bytesPerPixel: bytesPerPixel, colorSpace: colorSpace, tiles: tiles)
    }

    // --- [RENDERING] -------------------------------------------------------------------

    public func revision(at level: UInt16 = 0) throws(RenderingError) -> RasterRevision {
        let (format, depth) = try RenderingError.require(pixelFormat.bitmap, or: .unmet(.pixelFormat(pixelFormat)))
        try RenderingError.require(holds(level), .region)
        let size = extent(at: level)
        let bounds = try CGRect(x: 0, y: 0, width: size.width, height: size.height).finitePixelExtent().integral
        func plane(coverage: Bool) -> CIImage {
            CIImage(
                imageProvider: Provider(self, level: level, coverage: coverage), size: size.width, size.height, format: coverage ? .A8 : format, colorSpace: coverage ? nil : colorSpace,
                options: [.providerTileSize: Self.tileDimension])
        }
        let pixels = plane(coverage: false)
        let coverage = pixelFormat.layout.has_alpha ? nil : plane(coverage: true)
        let image =
            try coverage.map { alpha throws(RenderingError) in
                let mask = CIFilter.sourceInCompositing()
                (mask.inputImage, mask.backgroundImage) = (pixels, alpha)
                return try RenderingError.require(mask.outputImage, or: .renderFailed(nil))
            } ?? pixels
        return RasterRevision(source: image, id: .init(value: revisionID, level: level), bounds: bounds, colorSpace: colorSpace, layout: BitmapLayout(depth))
    }

    private final class Provider: NSObject, Sendable {
        let snapshot: RasterSnapshot
        let level: UInt16
        let coverage: Bool

        init(_ snapshot: RasterSnapshot, level: UInt16, coverage: Bool) { (self.snapshot, self.level, self.coverage) = (snapshot, level, coverage) }

        override func provideImageData(_ data: UnsafeMutableRawPointer, bytesPerRow stride: Int, origin x: Int, _ y: Int, size width: Int, _ height: Int, userInfo _: Any?) {
            let side = RasterSnapshot.tileDimension
            let pixel = coverage ? 1 : snapshot.bytesPerPixel
            let length = max(0, height - 1) * stride + width * pixel
            let columns = x..<(x + width)
            let rows = y..<(y + height)
            product(RasterSnapshot.cells(rows), RasterSnapshot.cells(columns)).forEach { row, column in
                let tile: Data? =
                    switch (Int32(exactly: column), Int32(exactly: row)) {
                    case (let across?, let down?): snapshot.tile(at: TileCoordinate(x: across, y: down, level: level))
                    default: nil
                    }
                var target = unsafe MutableRawSpan(_unsafeStart: data, byteCount: length)
                snapshot.copy(tile, left: column * side, top: row * side, columns: columns, rows: rows, into: &target, stride: stride, coverage: coverage)
            }
        }
    }

    private static func cells(_ span: Range<Int>) -> Range<Int> { span.isEmpty ? 0..<0 : (span.lowerBound / tileDimension)..<((span.upperBound - 1) / tileDimension + 1) }

    private func copy(_ tile: Data?, left: Int, top: Int, columns: Range<Int>, rows: Range<Int>, into target: inout MutableRawSpan, stride: Int, coverage: Bool) {
        let side = Self.tileDimension
        let pixel = coverage ? 1 : bytesPerPixel
        let across = columns.clamped(to: left..<(left + side))
        let down = rows.clamped(to: top..<(top + side))
        let rowBytes = across.count * pixel
        let contiguous = rowBytes == stride && across.count == side
        let (runs, length) = contiguous ? (1, rowBytes * down.count) : (down.count, rowBytes)
        let start = (down.lowerBound - rows.lowerBound) * stride + (across.lowerBound - columns.lowerBound) * pixel
        (0..<runs).forEach { offset in
            let to = start + offset * stride
            let destination = to..<(to + length)
            switch tile {
            case nil: target.updateSubrange(destination, repeating: 0)
            case .some where coverage: target.updateSubrange(destination, repeating: .max)
            case let tile?:
                let from = ((down.lowerBound - top + offset) * side + across.lowerBound - left) * pixel
                target.updateSubrange(destination, copying: tile.bytes.extracting(from..<(from + length)))
            }
        }
    }

    // --- [PATCHING] --------------------------------------------------------------------

    public func applying(_ patches: [TileCoordinate: Patch]) throws(RenderingError) -> Self {
        let whole = Self.tileDimension * Self.tileDimension * bytesPerPixel
        let changes = try patches.map { coordinate, patch throws(RenderingError) -> (TileCoordinate, Data?) in
            try RenderingError.require(holds(coordinate.level), .region)
            let size = extent(at: coordinate.level)
            try RenderingError.require((0..<size.width).contains(coordinate.left) && (0..<size.height).contains(coordinate.top), .region)
            switch patch {
            case .clear: return (coordinate, nil)
            case .replace(let texels):
                try RenderingError.require(texels.count <= whole, .capacity(texels.count, limit: whole))
                try RenderingError.require(texels.count.isMultiple(of: bytesPerPixel), .parameters)
                return (coordinate, texels.count == whole ? texels : texels + Data(count: whole - texels.count))
            }
        }.filter { coordinate, tile in tiles[coordinate] != tile }
        return changes.isEmpty ? self : holding(changes.reduce(into: tiles) { held, change in held[change.0] = change.1 })
    }

    public func merging(_ topLeftAligned: Self) throws(RenderingError) -> Self {
        try RenderingError.require(pixelFormat == topLeftAligned.pixelFormat, .pixelFormat(pixelFormat))
        try RenderingError.require(colorSpace == topLeftAligned.colorSpace, .parameters)
        let (width, height) = (max(pixelWidth, topLeftAligned.pixelWidth), max(pixelHeight, topLeftAligned.pixelHeight))
        let holdsTiles = topLeftAligned.tiles.allSatisfy { coordinate, tile in tiles[coordinate] == tile }
        let isHeld = holdsTiles && width == pixelWidth && height == pixelHeight
        return isHeld ? self : holding(tiles.merging(topLeftAligned.tiles) { _, incoming in incoming }, width: width, height: height)
    }

    // --- [CROPPING] --------------------------------------------------------------------

    public func cropped(to topLeftPixelRect: CGRect) -> Self {
        let whole = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        let area = topLeftPixelRect.hasFinitePixels ? topLeftPixelRect.intersection(whole).integral : .null
        switch area {
        case whole: return self
        case _ where area.hasFinitePixels:
            let output = holding([:], width: min(pixelWidth, Int(exactly: area.width) ?? pixelWidth), height: min(pixelHeight, Int(exactly: area.height) ?? pixelHeight))
            let side = Self.tileDimension
            let parts = tiles.lazy.filter { source, _ in output.holds(source.level) }.flatMap { source, tile -> [(target: TileCoordinate, left: Int, top: Int, tile: Data)] in
                let (own, size) = (extent(at: source.level), output.extent(at: source.level))
                let left = source.left - min(Int(area.minX) >> source.level, own.width - size.width)
                let top = source.top - min(Int(area.minY) >> source.level, own.height - size.height)
                let columns = Self.cells((left..<(left + side)).clamped(to: 0..<size.width))
                let rows = Self.cells((top..<(top + side)).clamped(to: 0..<size.height))
                return product(columns, rows).map { column, row in (TileCoordinate(x: Int32(column), y: Int32(row), level: source.level), left, top, tile) }
            }
            return output.holding(Dictionary(grouping: parts, by: \.target).mapValues(output.texels))
        default: return holding([:], width: 0, height: 0)
        }
    }

    private func texels(_ sources: [(target: TileCoordinate, left: Int, top: Int, tile: Data)]) -> Data {
        let side = Self.tileDimension
        let first = sources[0]
        let (left, top) = (first.target.left, first.target.top)
        let size = extent(at: first.target.level)
        let (right, bottom) = (min(left + side, size.width), min(top + side, size.height))
        switch (first.left, first.top, right - left, bottom - top) {
        case (left, top, side, side): return first.tile
        default:
            var texels = Data(count: side * side * bytesPerPixel)
            sources.forEach { source in
                var target = texels.mutableBytes
                copy(source.tile, left: source.left, top: source.top, columns: left..<right, rows: top..<bottom, into: &target, stride: side * bytesPerPixel, coverage: false)
            }
            return texels
        }
    }
}

@MemberwiseInit(.public) public struct TileCoordinate: Hashable, Sendable {
    public let x: Int32
    public let y: Int32
    public var level: UInt16 = 0

    fileprivate var left: Int { Int(x) * RasterSnapshot.tileDimension }
    fileprivate var top: Int { Int(y) * RasterSnapshot.tileDimension }
}
