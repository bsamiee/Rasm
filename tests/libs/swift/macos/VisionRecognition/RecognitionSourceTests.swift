internal import CoreGraphics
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

private let spots: [(region: NormalizedRect, corners: [CGPoint], quad: [CGPoint]?)] = [
    (
        NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), [CGPoint(x: 0.1, y: 0.6), CGPoint(x: 0.3, y: 0.6), CGPoint(x: 0.1, y: 0.2), CGPoint(x: 0.3, y: 0.2)],
        [CGPoint(x: 240, y: 270), CGPoint(x: 320, y: 270), CGPoint(x: 240, y: 390), CGPoint(x: 320, y: 390)]
    ),
    (
        NormalizedRect(x: 0.25, y: 0.375, width: 0.5, height: 0.5), [CGPoint(x: 0.1, y: 0.6), CGPoint(x: 0.3, y: 0.6), CGPoint(x: 0.1, y: 0.2), CGPoint(x: 0.3, y: 0.2)],
        [CGPoint(x: 240, y: 195), CGPoint(x: 320, y: 195), CGPoint(x: 240, y: 315), CGPoint(x: 320, y: 315)]
    ),
    (
        NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), [CGPoint(x: 0.125, y: 0.75), CGPoint(x: 0.75, y: 0.875), CGPoint(x: 0.25, y: 0.125), CGPoint(x: 1.625, y: 0.25)],
        [CGPoint(x: 250, y: 225), CGPoint(x: 500, y: 187.5), CGPoint(x: 300, y: 412.5), CGPoint(x: 850, y: 375)]
    ), (NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), [CGPoint(x: 0.125, y: 0.75), CGPoint(x: 0.75, y: 0.875), CGPoint(x: 0.25, y: 0.125), CGPoint(x: CGFloat.nan, y: 0.25)], nil)
]

private func isCancellation(_ error: RecognitionError) -> Bool {
    switch error {
    case .cancelled: true
    case .decodeFailed, .vision: false
    }
}

private func pairOfPictures() throws -> Data {
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 2, nil))
    CGImageDestinationAddImage(destination, try CGImage.drawn(width: 320, height: 240), nil)
    let primary: [CFString: Any] = [kCGImagePropertyPrimaryImage: true, kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue]
    CGImageDestinationAddImage(destination, try CGImage.drawn(width: 600, height: 800), primary as CFDictionary)
    try #require(CGImageDestinationFinalize(destination))
    return data as Data
}

private func thousandths(_ point: CGPoint) -> CGPoint {
    let (x, y): (CGFloat, CGFloat) = ((point.x * 1_000).rounded(), (point.y * 1_000).rounded())
    return CGPoint(x: x / 1_000, y: y / 1_000)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct RecognitionSourceTests {

    // --- [PICTURES]

    @Test(
        arguments: [false, true],
        [(nil, .right, CGSize(width: 800, height: 600)), (.up, .up, CGSize(width: 600, height: 800))] as [(stated: CGImagePropertyOrientation?, applied: CGImagePropertyOrientation, size: CGSize)])
    func thePrimaryPictureTurnsAsItSaysUnlessTheCallerSaysOtherwise(isFile: Bool, turn: (stated: CGImagePropertyOrientation?, applied: CGImagePropertyOrientation, size: CGSize)) async throws {
        let bytes = try pairOfPictures()
        let file = try TemporaryFolder.current.url.appending(component: "pair.heic")
        try bytes.write(to: file)
        let source: RecognitionSource = isFile ? .file(file) : .data(bytes)
        let (size, orientation) = try await source.withImage(orientation: turn.stated) { _, size, orientation in (size, orientation) }
        expectNoDifference(orientation, turn.applied)
        expectNoDifference(size, turn.size)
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

    @Test func aMissingFileAndUnreadableBytesFailApart() async throws {
        func status(of source: RecognitionSource) async throws -> CGImageSourceStatus?? {
            let refusal = try await #require(throws: RecognitionError.self) { try await source.withImage(orientation: nil) { _, _, _ in } }
            return switch refusal {
            case .decodeFailed(let status): status
            default: nil
            }
        }
        let missing = try await status(of: .file(TemporaryFolder.current.url.appending(component: "missing.heic")))
        expectNoDifference(missing, .some(nil))
        #expect(try await status(of: .data(Data("no picture".utf8)))?.map { status in status != .statusComplete } == true)
    }

    // --- [FAILURES]

    @Test(arguments: failures) func onlyVisionsOwnCancellationIsACancellation(error: any Error, isCancelled: Bool) {
        expectNoDifference(isCancellation(RecognitionError(classifying: error)), isCancelled)
    }

    @Test func aRequestCancelledWhileItRanDiscardsItsAnswer() async throws {
        let source = RecognitionSource.image(try CGImage.drawn(width: 4, height: 4))
        let refusal = try await #require(throws: RecognitionError.self) {
            try await Task {
                try await source.withImage(orientation: nil) { _, _, _ in
                    Task.cancelCurrent()
                    return 7
                }
            }.value
        }
        #expect(isCancellation(refusal), "\(refusal)")
    }

    @Test func aTaskCancelledBeforehandNeverReachesVision() async throws {
        let source = RecognitionSource.image(try CGImage.drawn(width: 4, height: 4))
        let entered = Recorded<Bool>()
        let refusal = try await #require(throws: RecognitionError.self) {
            try await Task {
                Task.cancelCurrent()
                try await source.withImage(orientation: nil) { _, _, _ in entered.append(true) }
            }.value
        }
        #expect(isCancellation(refusal), "\(refusal)")
        expectNoDifference(entered.elements, [])
    }

    @Test func noObservationsGiveNoLinesUnlessTheTaskWasCancelled() async throws {
        let output = RecognitionSource.Output(request: RecognizeTextRequest(), observations: [], imageSize: CGSize(width: 4, height: 4), orientation: .up)
        let lines = try await output.lines()
        expectNoDifference(lines, [])
        let refusal = try await #require(throws: RecognitionError.self) {
            try await Task {
                Task.cancelCurrent()
                return try await output.lines()
            }.value
        }
        #expect(isCancellation(refusal), "\(refusal)")
    }

    // --- [COORDINATES]

    @Test(arguments: spots) func aBoxInsideARegionLandsInTheWholePictureFromItsUpperLeft(region: NormalizedRect, corners: [CGPoint], quad: [CGPoint]?) {
        let points = corners.map { corner in NormalizedPoint(x: corner.x, y: corner.y) }
        let box = RectangleObservation(topLeft: points[0], topRight: points[1], bottomRight: points[3], bottomLeft: points[2])
        let placed = ImageSpace(size: CGSize(width: 800, height: 600), region: region).quad(box)
        let found = placed.map { quad in [quad.upperLeft, quad.upperRight, quad.lowerLeft, quad.lowerRight].map(thousandths) }
        expectNoDifference(found, quad)
    }
}
