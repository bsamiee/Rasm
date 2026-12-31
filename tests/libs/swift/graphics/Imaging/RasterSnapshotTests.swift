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

extension RasterSnapshot {
    fileprivate static let mosaic = Result {
        let places: [(column: Int, row: Int)] = [(0, 0), (2, 0), (0, 1), (1, 1), (2, 1)]
        let tiles = places.map { column, row -> (TileCoordinate, Data) in
            let levels = (0..<(256 * 256)).map { (index: Int) -> UInt8 in level(column * 256 + index % 256, row * 256 + index / 256) }
            return (TileCoordinate(x: Int32(column), y: Int32(row)), Data(levels))
        }
        return try RasterSnapshot(pixelWidth: 600, pixelHeight: 300, pixelFormat: .r8Unorm, tiles: Dictionary(uniqueKeysWithValues: tiles))
    }

    fileprivate func stored(_ x: Int, _ y: Int) -> UInt8 { tile(at: TileCoordinate(x: Int32(x / 256), y: Int32(y / 256)))?.dropFirst(y % 256 * 256 + x % 256).first ?? 0 }
}

private func level(_ x: Int, _ y: Int) -> UInt8 { x / 256 == 1 && y / 256 == 0 ? 0 : UInt8(1 + (x * 7 + y * 13) % 255) }

private func edges(of length: Int) -> [Int] { [0, 255, 256, 511, 512, length - 1].filter { position in position < length } }

// --- [TESTS] ---------------------------------------------------------------------------

struct RasterSnapshotTests {

    // --- [CROPS]

    @Test func aCropHoldsThePixelsOfItsRectangle() async throws {
        let mosaic = try RasterSnapshot.mosaic.get()
        await propertyCheck(
            input: Gen.int(in: 0...599), Gen.int(in: 0...299), Gen.int(in: 1...600), Gen.int(in: 1...300),
            perform: { x, y, width, height in
                let crop = mosaic.cropped(to: CGRect(x: x, y: y, width: width, height: height))
                expectNoDifference([crop.pixelWidth, crop.pixelHeight], [min(width, 600 - x), min(height, 300 - y)])
                let sites = edges(of: crop.pixelWidth).flatMap { column in edges(of: crop.pixelHeight).map { row in SIMD2(column, row) } }
                expectNoDifference(sites.filter { site in crop.stored(site.x, site.y) != level(x + site.x, y + site.y) }, [])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [
        CGRect.null, CGRect(x: 600, y: 0, width: 8, height: 8), CGRect(x: -8, y: 0, width: 8, height: 8), CGRect(x: 8, y: 8, width: -4, height: 4), CGRect(x: 8, y: 8, width: 4, height: -4)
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
        let older = try RasterSnapshot(pixelWidth: 256, pixelHeight: 512, pixelFormat: .r8Unorm, tiles: [origin: Data([1]), below: Data([2])])
        let newer = try RasterSnapshot(pixelWidth: 512, pixelHeight: 256, pixelFormat: .r8Unorm, tiles: [origin: Data([3]), right: Data([4])])
        let merged = try older.merging(newer)
        expectNoDifference([merged.pixelWidth, merged.pixelHeight], [512, 512])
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
