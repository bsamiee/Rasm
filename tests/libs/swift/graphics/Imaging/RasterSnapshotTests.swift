internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Foundation
internal import Metal
internal import PropertyBased
internal import Rendering
internal import Testing

@testable internal import Imaging

// --- [FIXTURES] ------------------------------------------------------------------------

private let origin = TileCoordinate(x: 0, y: 0)
private let mosaicSize = (width: 600, height: 300)

extension RasterSnapshot {
    fileprivate static let mosaic = Result {
        let places: [(column: Int, row: Int)] = [(0, 0), (2, 0), (0, 1), (1, 1), (2, 1)]
        let tiles = places.map { column, row -> (TileCoordinate, Data) in
            let levels = (0..<(tileDimension * tileDimension)).map { index in
                let (y, x) = index.quotientAndRemainder(dividingBy: tileDimension)
                return level(column * tileDimension + x, row * tileDimension + y)
            }
            return (TileCoordinate(x: Int32(column), y: Int32(row)), Data(levels))
        }
        return try RasterSnapshot(pixelWidth: mosaicSize.width, pixelHeight: mosaicSize.height, pixelFormat: .r8Unorm, tiles: Dictionary(uniqueKeysWithValues: tiles))
    }

    fileprivate func stored(_ x: Int, _ y: Int) -> UInt8 {
        let (column, left) = x.quotientAndRemainder(dividingBy: Self.tileDimension)
        let (row, top) = y.quotientAndRemainder(dividingBy: Self.tileDimension)
        return tile(at: TileCoordinate(x: Int32(column), y: Int32(row)))?.dropFirst(top * Self.tileDimension + left).first ?? 0
    }
}

private func level(_ x: Int, _ y: Int) -> UInt8 { x / RasterSnapshot.tileDimension == 1 && y < RasterSnapshot.tileDimension ? 0 : UInt8(1 + (x * 7 + y * 13) % 255) }

private func edges(of length: Int) -> [Int] { [0] + stride(from: RasterSnapshot.tileDimension, to: length, by: RasterSnapshot.tileDimension).flatMap { [$0 - 1, $0] } + [length - 1] }

// --- [TESTS] ---------------------------------------------------------------------------

struct RasterSnapshotTests {

    // --- [CROPS]

    @Test func aCropHoldsThePixelsOfItsRectangle() async throws {
        let mosaic = try RasterSnapshot.mosaic.get()
        await propertyCheck(
            input: Gen.int(in: 0...(mosaicSize.width - 1)), Gen.int(in: 0...(mosaicSize.height - 1)), Gen.int(in: 1...mosaicSize.width), Gen.int(in: 1...mosaicSize.height),
            perform: { x, y, width, height in
                let crop = mosaic.cropped(to: CGRect(x: x, y: y, width: width, height: height))
                expectNoDifference([crop.pixelWidth, crop.pixelHeight], [min(width, mosaicSize.width - x), min(height, mosaicSize.height - y)])
                let sites = edges(of: crop.pixelWidth).flatMap { column in edges(of: crop.pixelHeight).map { row in SIMD2(column, row) } }
                expectNoDifference(sites.filter { site in crop.stored(site.x, site.y) != level(x + site.x, y + site.y) }, [])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [
        CGRect.null, CGRect(x: mosaicSize.width, y: 0, width: 8, height: 8), CGRect(x: -8, y: 0, width: 8, height: 8), CGRect(x: 8, y: 8, width: -4, height: 4),
        CGRect(x: 8, y: 8, width: 4, height: -4)
    ]) func aRectangleOutsideThePictureOrWithNegativeSizeHoldsNothing(rectangle: CGRect) throws {
        let crop = try RasterSnapshot.mosaic.get().cropped(to: rectangle)
        expectNoDifference([crop.pixelWidth, crop.pixelHeight, crop.coordinates.count], [0, 0, 0])
    }

    @Test func aSinglePixelCropDropsTheSmallerLevels() throws {
        let half = TileCoordinate(x: 0, y: 0, level: 1)
        let last = TileCoordinate(x: 0, y: 0, level: 2)
        let tiles = [origin: Data([1, 2, 3, 4]), half: Data([5, 6]), last: Data([7])]
        let picture = try RasterSnapshot(pixelWidth: 4, pixelHeight: 1, pixelFormat: .r8Unorm, tiles: tiles)
        let crop = picture.cropped(to: CGRect(x: 3, y: 0, width: 1, height: 1))
        #expect(crop.coordinates == [origin])
        #expect(crop.tile(at: origin)?.first == 4)
        #expect(throws: RenderingError.unmet(.region)) { try crop.revision(at: 1) }
    }

    @Test func aSparseCropAtTheLastTileMovesItsPixelToTheOrigin() throws {
        let far = TileCoordinate(x: .max, y: .max)
        let edge = Int(Int32.max) * RasterSnapshot.tileDimension
        let picture = try RasterSnapshot(pixelWidth: edge + 1, pixelHeight: edge + 1, pixelFormat: .r8Unorm, tiles: [origin: Data([1]), far: Data([42])])
        let crop = picture.cropped(to: CGRect(x: edge, y: edge, width: 1, height: 1))
        #expect(crop.coordinates == [origin])
        #expect(crop.tile(at: origin)?.first == 42)
    }

    // --- [TILES]

    @Test func aTileIsDrawnAtItsPlaceFromTheTopLeft() async throws {
        let white = Data(repeating: .max, count: 2 * 4)
        let image = try RasterSnapshot(pixelWidth: 300, pixelHeight: 260, tiles: [TileCoordinate(x: 1, y: 1): white]).revision().image()
        let drawn = try await CIContext(options: [.useSoftwareRenderer: true]).floatPixels(of: image, in: image.extent)
        expectNoDifference(drawn.indices.filter { index in drawn[index].w > 0 }, [256 * 300 + 256, 256 * 300 + 257])
    }

    @Test(arguments: [(.replace(Data([1, 2, 3, 4])), true), (.replace(Data([1, 2, 3, 5])), false), (.clear, false)] as [(RasterSnapshot.Patch, Bool)]) func onlyAChangedTileMakesANewRevision(
        patch: RasterSnapshot.Patch, isSame: Bool
    ) throws {
        let snapshot = try RasterSnapshot(pixelWidth: 1, pixelHeight: 1, tiles: [origin: Data([1, 2, 3, 4])])
        let patched = try snapshot.applying([origin: patch])
        expectNoDifference(try patched.revision() == snapshot.revision(), isSame)
    }

    @Test(arguments: [(1, 4, .region), (0, 262_148, .capacity(262_148, limit: 262_144)), (0, 6, .parameters)] as [(Int32, Int, RenderingError.Requirement)]) func aTileThatDoesNotFitIsRefused(
        column: Int32, byteCount: Int, requirement: RenderingError.Requirement
    ) throws {
        let full = try RasterSnapshot(pixelWidth: 256, pixelHeight: 256, tiles: [origin: Data(count: 262_144)])
        #expect(throws: RenderingError.unmet(requirement)) { try full.applying([TileCoordinate(x: column, y: 0): .replace(Data(count: byteCount))]) }
    }

    // --- [MERGES]

    @Test func aMergeTakesTheNewerTileAndGrowsToHoldBoth() throws {
        let (right, below) = (TileCoordinate(x: 1, y: 0), TileCoordinate(x: 0, y: 1))
        let side = RasterSnapshot.tileDimension
        let older = try RasterSnapshot(pixelWidth: side, pixelHeight: 2 * side, pixelFormat: .r8Unorm, tiles: [origin: Data([1]), below: Data([2])])
        let newer = try RasterSnapshot(pixelWidth: 2 * side, pixelHeight: side, pixelFormat: .r8Unorm, tiles: [origin: Data([3]), right: Data([4])])
        let merged = try older.merging(newer)
        expectNoDifference([merged.pixelWidth, merged.pixelHeight], [newer.pixelWidth, older.pixelHeight])
        expectNoDifference([origin, right, below].map { tile in merged.tile(at: tile)?.first }, [3, 4, 2])
    }

    @Test func picturesStoredInAnotherFormatAreNotMerged() throws {
        let (gray, color) = try (RasterSnapshot(pixelWidth: 1, pixelHeight: 1, pixelFormat: .r8Unorm), RasterSnapshot(pixelWidth: 1, pixelHeight: 1))
        #expect(throws: RenderingError.unmet(.pixelFormat(.r8Unorm))) { try gray.merging(color) }
    }

    // --- [REVISIONS]

    @Test(arguments: [(.rgba16Unorm, .rgba16), (.rgba16Float, .rgba16Float), (.rgba32Float, .rgba32Float)] as [(MTLPixelFormat, BitmapLayout)]) func aRevisionPreservesTheRepresentationOfEachChannel(
        format: MTLPixelFormat, layout: BitmapLayout
    ) throws {
        let revision = try RasterSnapshot(pixelWidth: 1, pixelHeight: 1, pixelFormat: format).revision()
        #expect(revision.layout == layout)
    }

    @Test func aPictureWithoutAFiniteSizeHasNoRevision() { [CIImage.empty(), CIImage(color: .red)].forEach { image in #expect(throws: RenderingError.unmet(.region)) { try RasterRevision(image) } } }
}
