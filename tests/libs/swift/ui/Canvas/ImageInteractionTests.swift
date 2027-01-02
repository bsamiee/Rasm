internal import AppKit
internal import CoreGraphics
internal import CoreImage
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Imaging
internal import Rendering
internal import TestSupport
internal import Testing
internal import VisionKit

@testable internal import Canvas

// --- [TESTS] ---------------------------------------------------------------------------

struct ImageInteractionTests {
    private static func solid(_ color: SIMD4<UInt8>) -> Raster<SIMD4<UInt8>> { Raster(width: 2, height: 2) { _, _ in color } }
    private static let red = solid(SIMD4(255, 0, 0, 255))
    private static let blue = solid(SIMD4(0, 0, 255, 255))

    @MainActor @Test func aPictureMovedAndScaledPastItsViewIsStatedInPartsOfThatView() {
        let view = ImageInteractionView()
        view.placement = CGRect(x: -100, y: 25, width: 400, height: 200)
        expectNoDifference(view.contentsRect(for: view.overlay), CGRect(x: 0, y: 0, width: 1, height: 1))
        view.setFrameSize(CGSize(width: 200, height: 100))
        expectNoDifference(view.contentsRect(for: view.overlay), CGRect(x: -0.5, y: view.overlay.isFlipped ? 0.25 : -1.25, width: 2, height: 2))
    }

    @MainActor @Test func retiringTheOverlayClearsSelectionAndReleasesItsDelegate() {
        let view = ImageInteractionView()
        let overlay = view.overlay
        #expect(overlay.delegate === view)
        overlay.selectableItemsHighlighted = true
        view.retire()
        #expect(overlay.delegate == nil)
        #expect(!overlay.hasActiveTextSelection)
        #expect(!overlay.selectableItemsHighlighted)
        #expect(overlay.analysis == nil)
        let types: [ImageAnalysisOverlayView.InteractionTypes] = [.textSelection, .dataDetectors, .imageSubject]
        expectNoDifference(types.filter { view.overlayView(overlay, shouldBeginAt: .zero, forAnalysisType: $0) }, [])
    }

    @Test(arguments: [(127.0, 128), (128.0, 128), (CGFloat(128).nextUp, 182), (256.0, 256)] as [(CGFloat, Int)]) func pixelBucketsResolveExactHalfOctaves(desired: CGFloat, expected: Int) {
        let bucket = ImagePixelBucket.resolve(endpointSize: CGSize(width: desired, height: desired), displayScale: 1)
        expectNoDifference(bucket.maximumPixelDimension, expected)
    }

    @Test func pixelBucketCapsToNaturalAndAllowedDimensions() {
        let capped = ImagePixelBucket.resolve(endpointSize: CGSize(width: 200, height: 200), displayScale: 2, naturalPixelSize: CGSize(width: 40, height: 20), maximumAllowedDimension: 32)
        expectNoDifference(capped.maximumPixelDimension, 32)
        expectNoDifference(capped.targetPixelSize, CGSize(width: 32, height: 16))
    }

    @Test(arguments: [false, true]) func onlyTheCurrentAnalysisCanPublishAfterReselection(staleLast: Bool) throws {
        let request = ThumbnailRequest(.data(Data()), maximumPixelDimension: 16)
        let types = ImageAnalyzer.AnalysisTypes.text.rawValue
        let a = ImageAnalysisKey(request: request, types: types, locales: ["en-US"])
        let b = ImageAnalysisKey(request: request, types: types, locales: ["fr-FR"])
        var load = ImageLoad<ImageAnalysisKey, Int, CocoaError>.idle
        let first = load.begin(a)
        let other = load.begin(b)
        let current = load.begin(a)
        let ordered = [(first, 1), (other, 2), (current, 3)]
        let deliveries = staleLast ? Array(ordered.reversed()) : ordered
        let published = try deliveries.compactMap { invocation, value in try load.finish(.success(value), for: invocation, cancelled: false)?.get() }
        expectNoDifference(published, [3])
        expectNoDifference(try load.result(for: a)?.get(), 3)
        #expect(load.result(for: b) == nil)
        let repeated = load.finish(.failure(CocoaError(.fileReadUnknown)), for: current, cancelled: false)
        #expect(repeated == nil)
        expectNoDifference(load.shown?.value, 3)
        let pending = load.begin(b)
        load = .idle
        let retired = load.finish(.success(5), for: pending, cancelled: false)
        #expect(retired == nil)
        #expect(load.shown == nil)
    }

    @Test(arguments: [(false, true, 4), (false, false, nil), (true, true, 3), (true, false, 3)] as [(Bool, Bool, Int?)]) func onlyCancellationRestoresTheRetainedImage(
        cancelled: Bool, succeeds: Bool, shown: Int?
    ) {
        var load = ImageLoad<Int, Int, CocoaError>.finished(1, .success(3))
        let next = load.begin(2, retaining: load.shown)
        #expect(load.shown?.key == 1)
        #expect(load.shown?.value == 3)
        #expect(load.result(for: 2) == nil)
        let outcome: Result<Int, CocoaError> = succeeds ? .success(4) : .failure(CocoaError(.featureUnsupported))
        let published = load.finish(outcome, for: next, cancelled: cancelled)
        #expect(published == (cancelled ? nil : outcome))
        #expect(load.result(for: 2) == published)
        #expect(load.result(for: 1) == (cancelled ? .success(3) : nil))
        #expect(load.shown?.value == shown)
    }

    @Test func aCropUsesTheTopLeftOfTheTranslatedPictureAndKeepsItsCoverage() async throws {
        let red = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 0.5)).cropped(to: CGRect(x: 8, y: 21, width: 4, height: 1))
        let blue = CIImage(color: .blue).cropped(to: CGRect(x: 8, y: 20, width: 4, height: 1))
        let revision = try RasterRevision(red.composited(over: blue))
        let top = CGRect(x: 1, y: 0, width: 2, height: 1)
        let cropped = revision.image(in: top)
        expectNoDifference(cropped.extent, CGRect(x: 9, y: 21, width: 2, height: 1))
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let samples = try await context.floatPixels(of: cropped, in: cropped.extent)
        expectNoDifference(samples, [SIMD4(0.5, 0, 0, 0.5), SIMD4(0.5, 0, 0, 0.5)])
        let whole = ThumbnailRequest(raster: revision, maximumPixelDimension: 4)
        let empty = ThumbnailRequest(raster: revision, maximumPixelDimension: 4, region: .zero)
        #expect(whole != empty)
        await #expect(throws: RenderingError.unmet(.region)) { try await empty.picture() }
    }

    @Test(arguments: [CGFloat(0.25), 0.75]) func edgeTilesOwnOnlyTheirCellsAtHalfResolution(offset: CGFloat) throws {
        let extent = CGRect(x: 20, y: 10, width: 1_060, height: 1_046)
        let first = try RasterRevision(CIImage(color: .red).cropped(to: extent))
        let second = try RasterRevision(CIImage(color: .blue).cropped(to: extent))
        let bounds = CGRect(x: offset, y: offset, width: 530, height: 523)
        let tiles = RasterTile.covering(bounds, of: first, shownIn: bounds, pixelsPerPoint: 1)
        let last = try #require(tiles.last)
        expectNoDifference(tiles.map(\.cell.size), [CGSize(width: 512, height: 512), CGSize(width: 18, height: 512), CGSize(width: 512, height: 11), CGSize(width: 18, height: 11)])
        expectNoDifference(last.cell, CGRect(x: offset + 512, y: offset + 512, width: 18, height: 11))
        expectNoDifference(last.sample, last.cell)
        let region = CGRect(x: 1_024, y: 1_024, width: 36, height: 22)
        expectNoDifference(last.id, ThumbnailRequest(raster: first, maximumPixelDimension: 18, region: region))
        let visible = RasterTile.covering(last.cell, of: second, shownIn: bounds, pixelsPerPoint: 1)
        expectNoDifference(visible.map(\.id), [ThumbnailRequest(raster: second, maximumPixelDimension: 18, region: region)])
        let replacement = try #require(visible.first)
        #expect(replacement.id != last.id)
        expectNoDifference(replacement.cell, last.cell)
        let leading = try #require(tiles.first)
        expectNoDifference(leading.id, ThumbnailRequest(raster: first, maximumPixelDimension: 513, region: CGRect(x: 0, y: 0, width: 1_026, height: 1_026)))
        expectNoDifference(leading.sample.size, CGSize(width: 513, height: 513))
        #expect(leading.cell.maxX == last.cell.minX)
        #expect(leading.cell.maxY == last.cell.minY)
        expectNoDifference(leading.sample.intersection(last.cell).size, CGSize(width: 1, height: 1))
        let visibleRows = [leading.cell.width, leading.cell.width.nextUp].map { width in
            let viewport = CGRect(x: offset, y: offset, width: width, height: leading.cell.height)
            return RasterTile.covering(viewport, of: first, shownIn: bounds, pixelsPerPoint: 1).map(\.id)
        }
        expectNoDifference(visibleRows, [[leading.id], tiles.prefix(2).map(\.id)])
    }

    @Test(.temporaryFolder) func aFileReplacedUnderItsNameIsAnotherPicture() async throws {
        let file = try TemporaryFolder.current.url.appending(path: "sample.png")
        try Self.red.image().encoded().write(to: file, options: .atomic)
        let (shown, waiting) = (ThumbnailRequest(.file(file), maximumPixelDimension: 16), ThumbnailRequest(.file(file), maximumPixelDimension: 32))
        #expect(shown.sourceFamily.isCurrent)
        async let selected = shown.picture()
        async let hovered = ThumbnailRequest(.file(file), maximumPixelDimension: 16).picture()
        let (decoded, preview) = try await (selected, hovered)
        #expect(decoded.pixels === preview.pixels)
        expectNoDifference(try Raster(decoded.pixels), Self.red)

        try Self.blue.image().encoded().write(to: file, options: .atomic)
        let replacement = ThumbnailRequest(.file(file), maximumPixelDimension: 16)
        #expect(!shown.sourceFamily.isCurrent)
        #expect(replacement.sourceFamily.isCurrent)
        #expect(replacement.sourceFamily != shown.sourceFamily)
        await #expect(throws: RenderingError.cancelled) { try await waiting.picture() }
        await #expect(throws: RenderingError.cancelled) { try await shown.picture() }
        let blue = try await replacement.picture()
        expectNoDifference(try Raster(blue.pixels), Self.blue)
        #expect(replacement.heldPicture == nil)
        try FileManager.default.removeItem(at: file)
        #expect(!replacement.sourceFamily.isCurrent)
        await #expect(throws: RenderingError.cancelled) { try await replacement.picture() }
    }

    @Test(.temporaryFolder) func aFileWithoutAVersionIsReadAnewForEachRequest() async throws {
        let missing = try TemporaryFolder.current.url.appending(path: "missing.png")
        let family = ThumbnailRequest(.file(missing), maximumPixelDimension: 16).sourceFamily
        #expect(!family.isReusable)
        #expect(family != ThumbnailRequest(.file(missing), maximumPixelDimension: 16).sourceFamily)
        func read(_ size: Int, replacingWith source: Raster<SIMD4<UInt8>>) async throws {
            let request = ThumbnailRequest(sourceFamily: family, maximumPixelDimension: size)
            #expect(request.sourceFamily == family)
            try source.image().encoded().write(to: missing, options: .atomic)
            let decoded = try await request.picture()
            expectNoDifference(try Raster(decoded.pixels), source)
            #expect(request.heldPicture == nil)
        }
        try await read(4, replacingWith: Self.red)
        try await read(8, replacingWith: Self.blue)
        try await read(4, replacingWith: Self.solid(SIMD4(0, 255, 0, 255)))
    }

    @Test func equalDataSharesItsPictureAndACancelledReaderCannotTakeTheCachedHit() async throws {
        let data = try Self.red.image().encoded()
        let requests = [data, Data(Array(data))].map { data in ThumbnailRequest(.data(data), maximumPixelDimension: 16) }
        expectNoDifference(requests[0], requests[1])
        #expect(requests[0].sourceFamily.isReusable)
        async let first = requests[0].picture()
        async let second = requests[1].picture()
        let (a, b) = try await (first, second)
        #expect(a.pixels === b.pixels)
        #expect(requests[1].heldPicture?.pixels === a.pixels)
        let cancelled = Task {
            Task.cancelCurrent()
            return try await requests[0].picture()
        }
        await #expect(throws: RenderingError.cancelled) { try await cancelled.value }
        let latest = try await requests[1].picture()
        #expect(latest.pixels === a.pixels)
    }
}
