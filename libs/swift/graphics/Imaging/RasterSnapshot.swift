internal import Algorithms
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
public import Foundation
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct TileCoordinate: Hashable, Sendable {
    public let x: Int32
    public let y: Int32
    public var level: UInt16 = 0

    fileprivate var left: Int { Int(x) * RasterSnapshot.tileDimension }
    fileprivate var top: Int { Int(y) * RasterSnapshot.tileDimension }
}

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
        let block = imaging_pixel_layout(format: pixelFormat, options: []).block
        try RenderingError.require(pixelWidth >= 0 && pixelHeight >= 0 && block.width == 1 && block.height == 1, .parameters)
        let space = colorSpace ?? CGColorSpace(name: pixelFormat == .rgba16Float || pixelFormat == .rgba32Float ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.sRGB)
        self = try Self(width: pixelWidth, height: pixelHeight, format: pixelFormat, bytesPerPixel: block.bytes, colorSpace: space, tiles: [:]).applying(tiles.mapValues(Patch.replace))
    }

    private init(width: Int, height: Int, format: MTLPixelFormat, bytesPerPixel: Int, colorSpace: CGColorSpace?, tiles: [TileCoordinate: Data]) {
        (pixelWidth, pixelHeight, pixelFormat, self.bytesPerPixel, self.colorSpace, self.tiles) = (width, height, format, bytesPerPixel, colorSpace, tiles)
    }

    private func holding(_ tiles: [TileCoordinate: Data], width: Int? = nil, height: Int? = nil) -> Self {
        Self(width: width ?? pixelWidth, height: height ?? pixelHeight, format: pixelFormat, bytesPerPixel: bytesPerPixel, colorSpace: colorSpace, tiles: tiles)
    }

    public var coordinates: Set<TileCoordinate> { Set(tiles.keys) }

    public func tile(at coordinate: TileCoordinate) -> Data? { tiles[coordinate] }

    private func extent(at level: UInt16) -> (width: Int, height: Int) { (min(pixelWidth, max(1, pixelWidth >> level)), min(pixelHeight, max(1, pixelHeight >> level))) }

    public static func == (left: Self, right: Self) -> Bool {
        left.revisionID == right.revisionID
            || (left.pixelWidth == right.pixelWidth && left.pixelHeight == right.pixelHeight && left.pixelFormat == right.pixelFormat && left.colorSpace == right.colorSpace
                && left.tiles == right.tiles)
    }

    // --- [RENDERING]

    public func revision(at level: UInt16 = 0) throws(RenderingError) -> RasterRevision {
        let format: CIFormat =
            switch pixelFormat.bitmapFormat {
            case let format?: format
            case nil: throw .unmet(.pixelFormat(pixelFormat))
            }
        let depth: BitmapLayout.Depth =
            switch format {
            case .A8, .R8, .RG8, .RGBA8, .BGRA8: .byte
            case .R16, .RG16, .RGBA16: .short
            case .Rf, .RGf, .RGBAf: .float
            default: .half
            }
        let size = extent(at: level)
        let bounds = try CGRect(x: 0, y: 0, width: size.width, height: size.height).finitePixelExtent().integral
        let side = CGFloat(Self.tileDimension)
        return RasterRevision(id: .init(value: revisionID, level: level), bounds: bounds, colorSpace: colorSpace, layout: BitmapLayout(depth)) { region in
            let shown = tiles.compactMap { coordinate, tile -> CIImage? in
                let place = CGRect(x: CGFloat(coordinate.left), y: bounds.maxY - CGFloat(coordinate.top) - side, width: side, height: side)
                return coordinate.level == level && place.intersects(region)
                    ? CIImage(bitmapData: tile, bytesPerRow: Self.tileDimension * bytesPerPixel, size: place.size, format: format, colorSpace: colorSpace).transformed(
                        by: CGAffineTransform(translationX: place.minX, y: place.minY)
                    ).cropped(to: region) : nil
            }
            return Self.composite(shown[...]).composited(over: CIImage(color: .clear).cropped(to: region))
        }
    }

    private static func composite(_ images: ArraySlice<CIImage>) -> CIImage {
        switch images.count {
        case 0: return .empty()
        case 1: return images[images.startIndex]
        default:
            let middle = images.startIndex + images.count / 2
            return composite(images[..<middle]).composited(over: composite(images[middle...]))
        }
    }

    // --- [PATCHING]

    public func applying(_ patches: [TileCoordinate: Patch]) throws(RenderingError) -> Self {
        let whole = Self.tileDimension * Self.tileDimension * bytesPerPixel
        let changes = try patches.map { coordinate, patch throws(RenderingError) -> (TileCoordinate, Data?) in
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
            let output = holding([:], width: Int(area.width), height: Int(area.height))
            let kept = Set(tiles.keys.map(\.level)).flatMap { level -> [(TileCoordinate, Data)] in
                let (own, size) = (extent(at: level), output.extent(at: level))
                let (left, top): (Int, Int) = (Int(area.minX) >> level, Int(area.minY) >> level)
                let corner = (left: min(left, own.width - size.width), top: min(top, own.height - size.height))
                let (lastRow, lastColumn) = ((size.height - 1) / Self.tileDimension, (size.width - 1) / Self.tileDimension)
                return product(0...lastRow, 0...lastColumn).compactMap { row, column in
                    let coordinate = TileCoordinate(x: Int32(column), y: Int32(row), level: level)
                    return texels(of: coordinate, from: corner, within: size).map { tile in (coordinate, tile) }
                }
            }
            return output.holding(Dictionary(uniqueKeysWithValues: kept))
        default: return holding([:], width: 0, height: 0)
        }
    }

    private func texels(of coordinate: TileCoordinate, from corner: (left: Int, top: Int), within size: (width: Int, height: Int)) -> Data? {
        let side = Self.tileDimension
        let (left, top) = (corner.left + coordinate.left, corner.top + coordinate.top)
        let (right, bottom) = (min(left + side, corner.left + size.width), min(top + side, corner.top + size.height))
        let (firstRow, lastRow) = (top / side, (bottom - 1) / side)
        let (firstColumn, lastColumn) = (left / side, (right - 1) / side)
        let sources = product(firstRow...lastRow, firstColumn...lastColumn).compactMap { row, column in
            tiles[TileCoordinate(x: Int32(column), y: Int32(row), level: coordinate.level)].map { tile in (left: column * side, top: row * side, tile: tile) }
        }
        var texels = Data(count: side * side * bytesPerPixel)
        var target = texels.mutableBytes
        sources.forEach { source in
            let columns = max(left, source.left)..<min(right, source.left + side)
            let length = columns.count * bytesPerPixel
            let bytes = source.tile.bytes
            (max(top, source.top)..<min(bottom, source.top + side)).forEach { line in
                let from = ((line - source.top) * side + columns.lowerBound - source.left) * bytesPerPixel
                let to = ((line - top) * side + columns.lowerBound - left) * bytesPerPixel
                target.updateSubrange(to..<(to + length), copying: bytes.extracting(from..<(from + length)))
            }
        }
        return sources.isEmpty ? nil : texels
    }
}
