internal import CasePathsCore
internal import CoreGraphics
internal import CoreVideo
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import ImageIO
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers
internal import Vision

@testable internal import VisionRecognition

// --- [FIXTURES] ------------------------------------------------------------------------

private let failures: [(error: any Error, isCancelled: Bool)] = [
    (CancellationError(), true), (VisionError.requestCancelled("stopped"), true), (NSError(domain: VNErrorDomain, code: VNErrorCode.requestCancelled.rawValue), true),
    (VisionError.invalidImage("empty"), false), (NSError(domain: "com.example", code: VNErrorCode.requestCancelled.rawValue), false)
]

private let spots: [(region: NormalizedRect, box: RectangleObservation, quad: [CGPoint]?)] = {
    let region = NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
    let box = RectangleObservation(topLeft: .init(x: 0.1, y: 0.6), topRight: .init(x: 0.3, y: 0.6), bottomRight: .init(x: 0.3, y: 0.2), bottomLeft: .init(x: 0.1, y: 0.2))
    let skewed = RectangleObservation(topLeft: .init(x: 0.125, y: 0.75), topRight: .init(x: 0.75, y: 0.875), bottomRight: .init(x: 1.625, y: 0.25), bottomLeft: .init(x: 0.25, y: 0.125))
    let invalid = RectangleObservation(topLeft: skewed.topLeft, topRight: skewed.topRight, bottomRight: .init(x: .nan, y: 0.25), bottomLeft: skewed.bottomLeft)
    return [
        (region, box, [.init(x: 240, y: 270), .init(x: 320, y: 270), .init(x: 240, y: 390), .init(x: 320, y: 390)]),
        (.init(x: 0.25, y: 0.375, width: 0.5, height: 0.5), box, [.init(x: 240, y: 195), .init(x: 320, y: 195), .init(x: 240, y: 315), .init(x: 320, y: 315)]),
        (region, skewed, [.init(x: 250, y: 225), .init(x: 500, y: 187.5), .init(x: 300, y: 412.5), .init(x: 850, y: 375)]), (region, invalid, nil)
    ]
}()

private func thousandths(_ point: CGPoint) -> CGPoint {
    let (x, y): (CGFloat, CGFloat) = ((point.x * 1_000).rounded(), (point.y * 1_000).rounded())
    return CGPoint(x: x / 1_000, y: y / 1_000)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct RecognitionSourceTests {

    // --- [PICTURES]

    @Test(
        .temporaryFolder,
        arguments: [(nil, .right, CGSize(width: 800, height: 600)), (.up, .up, CGSize(width: 600, height: 800))] as [(CGImagePropertyOrientation?, CGImagePropertyOrientation, CGSize)])
    func thePrimaryPictureTurnsAsItSaysUnlessTheCallerSaysOtherwise(stated: CGImagePropertyOrientation?, applied: CGImagePropertyOrientation, expected: CGSize) async throws {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 2, nil))
        CGImageDestinationAddImage(destination, try CGImage.drawn(width: 320, height: 240), nil)
        let primary: [CFString: Any] = [kCGImagePropertyPrimaryImage: true, kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue]
        CGImageDestinationAddImage(destination, try CGImage.drawn(width: 600, height: 800), primary as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        let bytes = data as Data
        let file = try TemporaryFolder.current.url.appending(component: "pair.heic")
        try bytes.write(to: file)
        func read(_ source: RecognitionSource) async throws -> CGSize {
            try await source.withImage(orientation: stated) { _, size, orientation in
                expectNoDifference(orientation, applied)
                return size
            }
        }
        let sizes = try await [read(.file(file)), read(.data(bytes))]
        expectNoDifference(sizes, [expected, expected])
    }

    @Test(
        arguments: [(.up, false), (.upMirrored, false), (.down, false), (.downMirrored, false), (.left, true), (.leftMirrored, true), (.right, true), (.rightMirrored, true)]
            as [(CGImagePropertyOrientation, Bool)]) func aQuarterTurnExchangesTheSidesOfAPicture(orientation: CGImagePropertyOrientation, isTurned: Bool) async throws
    {
        let source = RecognitionSource.image(try CGImage.drawn(width: 600, height: 800))
        let (size, applied) = try await source.withImage(orientation: orientation) { _, size, applied in (size, applied) }
        expectNoDifference(size, isTurned ? CGSize(width: 800, height: 600) : CGSize(width: 600, height: 800))
        expectNoDifference(applied, orientation)
    }

    @Test func pixelsStayAliveThroughTheSuspendedRequestAndLeaveWithIt() async throws {
        let format = CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA)
        var pixels: CVReadOnlyPixelBuffer? = try CVReadOnlyPixelBuffer(CVMutablePixelBuffer(.init(pixelFormatType: format, size: .init(width: 16, height: 32))))
        weak let held = pixels
        let (calls, suspend) = Call<CGSize, Void>.held()
        func respond() async throws {
            let call = try await calls.requireFirst()
            expectNoDifference(call.input, CGSize(width: 32, height: 16))
            call.answer()
        }
        async let response: Void = respond()
        try await RecognitionSource.pixels(#require(pixels.take())).withImage(orientation: .right) { _, size, applied in
            try await suspend(size)
            #expect(held != nil)
            expectNoDifference(applied, .right)
        }
        try await response
        #expect(held == nil)
    }

    @Test(.temporaryFolder) func aMissingFileAndUnreadableBytesFailApart() async throws {
        func status(of source: RecognitionSource) async throws -> CGImageSourceStatus? {
            let refusal = try await #require(throws: RecognitionError.self) { try await source.withImage(orientation: nil) { _, _, _ in } }
            return try #require(refusal[case: \.decodeFailed])
        }
        let missing = try await status(of: .file(TemporaryFolder.current.url.appending(component: "missing.heic")))
        expectNoDifference(missing, nil)
        let reason = try #require(await status(of: .data(Data("no picture".utf8))))
        #expect(reason != .statusComplete)
    }

    @Test(.temporaryFolder) func aMixedRequestFailsBeforeVisionWhenThePictureIsMissing() async throws(any Error) {
        let source = RecognitionSource.file(try TemporaryFolder.current.url.appending(component: "missing.heic"))
        let read = { @Sendable in try await source.perform(RecognizeTextRequest(), RecognizeDocumentsRequest(), DetectDocumentSegmentationRequest(), orientation: .right) }
        let failure = try await #require(throws: RecognitionError.self) { try await read() }
        #expect(failure.is(\.decodeFailed))
        let cancelled = try await #require(throws: RecognitionError.self) {
            try await Task {
                Task.cancelCurrent()
                return try await read()
            }.value
        }
        #expect(cancelled.is(\.cancelled))
    }

    // --- [FAILURES]

    @Test(arguments: failures) func onlyVisionsOwnCancellationIsACancellation(error: any Error, isCancelled: Bool) {
        expectNoDifference(RecognitionError(classifying: error).is(\.cancelled), isCancelled)
    }

    @Test(arguments: [0, 1]) func cancellationBeforeOrDuringRecognitionDiscardsTheAnswer(expectedCalls: Int) async throws {
        let source = RecognitionSource.image(try CGImage.drawn(width: 4, height: 4))
        try await confirmation(expectedCount: expectedCalls) { entered in
            let refusal = try await #require(throws: RecognitionError.self) {
                try await Task {
                    switch expectedCalls {
                    case 0: Task.cancelCurrent()
                    default: ()
                    }
                    return try await source.withImage(orientation: nil) { _, _, _ in
                        entered()
                        Task.cancelCurrent()
                        return 7
                    }
                }.value
            }
            #expect(refusal.is(\.cancelled), "\(refusal)")
        }
    }

    @Test func noObservationsGiveNoLinesUnlessTheTaskWasCancelled() async throws {
        let output = RecognitionSource.Output(request: RecognizeTextRequest(), observations: [], imageSize: CGSize(width: 4, height: 4), orientation: .up)
        let lines = try await output.lines()
        #expect(lines.isEmpty)
        let refusal = try await #require(throws: RecognitionError.self) {
            try await Task {
                Task.cancelCurrent()
                return try await output.lines()
            }.value
        }
        #expect(refusal.is(\.cancelled), "\(refusal)")
    }

    // --- [COORDINATES]

    @Test(arguments: spots) func aBoxInsideARegionLandsInTheWholePictureFromItsUpperLeft(region: NormalizedRect, box: RectangleObservation, quad: [CGPoint]?) {
        let placed = ImageSpace(size: CGSize(width: 800, height: 600), region: region).quad(box)
        let found = placed.map { quad in [quad.upperLeft, quad.upperRight, quad.lowerLeft, quad.lowerRight].map(thousandths) }
        expectNoDifference(found, quad)
    }
}
