internal import Algorithms
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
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

    // --- [RENDERING]

    public func revision(at level: UInt16 = 0) throws(RenderingError) -> RasterRevision {
        let (format, depth) = try RenderingError.require(pixelFormat.bitmap, or: .unmet(.pixelFormat(pixelFormat)))
        try RenderingError.require(holds(level), .region)
        let size = extent(at: level)
        let bounds = try CGRect(x: 0, y: 0, width: size.width, height: size.height).finitePixelExtent().integral
        let side = CGFloat(Self.tileDimension)
        return RasterRevision(id: .init(value: revisionID, level: level), bounds: bounds, colorSpace: colorSpace, layout: BitmapLayout(depth)) { region in
            let (columns, rows) = (region.minX..<region.maxX, (bounds.maxY - region.maxY)..<(bounds.maxY - region.minY))
            let shown = held(at: level, columns: columns, rows: rows).map { coordinate, tile in
                let place = CGRect(x: CGFloat(coordinate.left), y: bounds.maxY - CGFloat(coordinate.top) - side, width: side, height: side)
                return CIImage(bitmapData: tile, bytesPerRow: Self.tileDimension * bytesPerPixel, size: place.size, format: format, colorSpace: colorSpace).transformed(
                    by: CGAffineTransform(translationX: place.minX, y: place.minY)
                ).cropped(to: region)
            }
            return CIImage.composite(shown[...]).composited(over: CIImage(color: .clear).cropped(to: region))
        }
    }

    private func held(at level: UInt16, columns: Range<CGFloat>, rows: Range<CGFloat>) -> [(key: TileCoordinate, value: Data)] {
        func cells(_ span: Range<CGFloat>) -> Range<Int> {
            let side = CGFloat(Self.tileDimension)
            return (Int(span.lowerBound / side)..<Int((span.upperBound / side).rounded(.up))).clamped(to: 0..<(Int(Int32.max) + 1))
        }
        let (across, down) = (cells(columns), cells(rows))
        return across.count * down.count < tiles.count
            ? product(down, across).compactMap { y, x in
                let coordinate = TileCoordinate(x: Int32(x), y: Int32(y), level: level)
                return tiles[coordinate].map { tile in (key: coordinate, value: tile) }
            } : tiles.compactMap { coordinate, tile in coordinate.level == level && across.contains(Int(coordinate.x)) && down.contains(Int(coordinate.y)) ? (key: coordinate, value: tile) : nil }
    }

    // --- [PATCHING]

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
                return (coordinate, texels + Data(count: whole - texels.count))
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

    // --- [CROPPING]

    public func cropped(to topLeftPixelRect: CGRect) -> Self {
        let whole = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        let area = topLeftPixelRect.hasFinitePixels ? topLeftPixelRect.intersection(whole).integral : .null
        switch area {
        case whole: return self
        case _ where area.hasFinitePixels:
            let output = holding([:], width: min(pixelWidth, Int(exactly: area.width) ?? pixelWidth), height: min(pixelHeight, Int(exactly: area.height) ?? pixelHeight))
            let side = Self.tileDimension
            func cells(_ offset: Int, within length: Int) -> Range<Int> {
                let range = (offset..<(offset + side)).clamped(to: 0..<length)
                return range.isEmpty ? 0..<0 : (range.lowerBound / side)..<((range.upperBound - 1) / side + 1)
            }
            let parts = tiles.lazy.filter { source, _ in output.holds(source.level) }.flatMap { source, tile -> [(target: TileCoordinate, left: Int, top: Int, tile: Data)] in
                let (own, size) = (extent(at: source.level), output.extent(at: source.level))
                let left = source.left - min(Int(area.minX) >> source.level, own.width - size.width)
                let top = source.top - min(Int(area.minY) >> source.level, own.height - size.height)
                return product(cells(left, within: size.width), cells(top, within: size.height)).map { column, row in
                    (TileCoordinate(x: Int32(column), y: Int32(row), level: source.level), left, top, tile)
                }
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
            func fill(_ target: consuming MutableRawSpan) {
                sources.forEach { source in
                    let columns = max(left, source.left)..<min(right, source.left + side)
                    let length = columns.count * bytesPerPixel
                    (max(top, source.top)..<min(bottom, source.top + side)).forEach { line in
                        let from = ((line - source.top) * side + columns.lowerBound - source.left) * bytesPerPixel
                        let to = ((line - top) * side + columns.lowerBound - left) * bytesPerPixel
                        target.updateSubrange(to..<(to + length), copying: source.tile.bytes.extracting(from..<(from + length)))
                    }
                }
            }
            var texels = Data(count: side * side * bytesPerPixel)
            fill(texels.mutableBytes)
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
