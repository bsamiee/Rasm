import AppKit
import CoreGraphics
import Foundation
import Interface
import PaperKit
import PencilKit
import Testing
import XCTest

// --- [OPERATIONS] ----------------------------------------------------------------------

@Test
func anEmptyInputUpdateRemovesThePredictedStrokeTail() throws {
    func sample(_ x: CGFloat, _ y: CGFloat, at time: TimeInterval) -> PKStrokePoint {
        PKStrokePoint(location: CGPoint(x: x, y: y), timeOffset: time, size: CGSize(width: 1, height: 1), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
    }

    guard var stroke = InProgressInkStroke(ink: PKInk(.pen), creationDate: .now) else {
        Issue.record("Could not begin the stroke")
        return
    }
    let actual = [sample(1, 2, at: 0), sample(3, 2, at: 0.1)]
    let predicted = sample(3, 4, at: 0.2)
    try stroke.append(actual: actual, predicted: CollectionOfOne(predicted))
    let confirmed = actual.map(\.location)
    let preview = stroke.preview
    let showsPrediction = preview?.path.map(\.location) == confirmed + [predicted.location]
    #expect(showsPrediction)

    try stroke.append(actual: EmptyCollection<PKStrokePoint>())
    let retracted = stroke.preview
    let committed = stroke.finish()
    let previewRetracted = retracted?.path.map(\.location) == confirmed
    let finishedWithActualPoints = committed?.path.map(\.location) == confirmed
    #expect(preview?.id == retracted?.id && retracted?.id == committed?.id)
    #expect(previewRetracted)
    #expect(finishedWithActualPoints)
}

@MainActor
final class PaperMarkupTests: XCTestCase {
    func testPaperMarkupPreservesInkIdentityAndAppearance() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 48, height: 32)
        let mask = NSBezierPath(rect: CGRect(x: 2, y: 0, width: 15, height: 24))
        mask.appendRect(CGRect(x: 24, y: 0, width: 15, height: 24))
        let ink = PKInk(.marker, color: .blue)
        let group = UUID()
        let points = [5, 18, 35].enumerated().map { index, x in
            PKStrokePoint(
                location: CGPoint(x: x, y: 12),
                timeOffset: Double(index) / 10,
                size: CGSize(width: 5, height: 5),
                opacity: 0.6,
                force: 0.8,
                azimuth: 0,
                altitude: .pi / 2,
            )
        }
        let path = PKStrokePath(controlPoints: points, creationDate: Date(timeIntervalSince1970: 123))
        let strokes = [UInt32(20), 21].enumerated().map { index, seed in
            PKStroke(
                ink: ink,
                path: path,
                transform: CGAffineTransform(translationX: CGFloat(index + 1), y: 3),
                mask: mask,
                randomSeed: seed,
                id: UUID(),
                renderGroupID: group,
                renderState: .init(grainOffset: CGPoint(x: 2, y: 5)),
            )
        }
        func pixels(_ drawing: PKDrawing) throws -> Data {
            let image = unsafe drawing.image(from: bounds, scale: 1).cgImage(forProposedRect: nil, context: nil, hints: nil)
            let data = try XCTUnwrap(image?.dataProvider?.data)
            return data as Data
        }
        let drawing = PKDrawing(strokes: strokes)
        let source = try PKDrawing(data: drawing.dataRepresentation())
        let expected = source.strokes
        let reference = try pixels(source)
        let blank = PKDrawing()
        XCTAssertNotEqual(reference, try pixels(blank))
        let empty = try XCTUnwrap(PKDrawing(paperMarkup: PaperMarkup(drawing: blank, bounds: bounds)))
        XCTAssertTrue(empty.strokes.isEmpty)
        var paper = PaperMarkup(drawing: source, bounds: bounds)
        let archived = try await paper.dataRepresentation()
        for document in [paper, try PaperMarkup(dataRepresentation: archived)] {
            let restored = try XCTUnwrap(PKDrawing(paperMarkup: document))
            let actual = restored.strokes
            func preserved<Value: Equatable>(_ key: KeyPath<PKStroke, Value>) -> Bool {
                actual.map { stroke in stroke[keyPath: key] } == expected.map { stroke in stroke[keyPath: key] }
            }
            let identity = preserved(\.id) && preserved(\.path.id)
            let geometry = preserved(\.transform) && preserved(\.mask?.cgPath) && preserved(\.maskedPathRanges)
            let rendering = preserved(\.renderGroupID) && preserved(\.renderState) && preserved(\.randomSeed)
            let samePixels = try pixels(restored) == reference
            XCTAssertTrue(identity)
            XCTAssertTrue(geometry)
            XCTAssertTrue(rendering)
            XCTAssertTrue(samePixels)
        }
        paper.backgroundColor = .black
        XCTAssertNil(PKDrawing(paperMarkup: paper))
        paper.backgroundColor = nil
        paper.insertNewShape(configuration: ShapeConfiguration(type: .rectangle), frame: bounds)
        XCTAssertEqual(paper.subelements.count, strokes.count + 1)
        XCTAssertNil(PKDrawing(paperMarkup: paper))
    }
}
