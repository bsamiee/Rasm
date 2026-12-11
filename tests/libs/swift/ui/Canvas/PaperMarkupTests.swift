import AppKit
import CoreGraphics
import CustomDump
import Foundation
internal import Canvas
import PaperKit
import PencilKit
import TestSupport
import Testing

// --- [SUITE] ---------------------------------------------------------------------------

@Suite(
    "PaperMarkup Round-Trip",
    .enabled(if: TestHost.hasBundleIdentifier, "PencilKit PKReplicaManager requires a bundled test host with CFBundleIdentifier"),
)
@MainActor
struct PaperMarkupTests {
    private func pixels(of drawing: PKDrawing, in bounds: CGRect) throws -> Data {
        let nsImage = drawing.image(from: bounds, scale: 1)
        let cgImage = try #require(unsafe nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let data = try #require(cgImage.dataProvider?.data)
        return data as Data
    }

    @Test("PaperMarkup preserves ink identity, geometry, rendering state, and pixels")
    func paperMarkupPreservesInkIdentityAndAppearance() async throws {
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
        let path = PKStrokePath(controlPoints: points, creationDate: .testEpoch)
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

        let drawing = PKDrawing(strokes: strokes)
        let source = try PKDrawing(data: drawing.dataRepresentation())
        let expected = source.strokes
        let reference = try pixels(of: source, in: bounds)
        let blank = PKDrawing()
        #expect(try pixels(of: blank, in: bounds) != reference)

        let empty = try #require(PKDrawing(paperMarkup: PaperMarkup(drawing: blank, bounds: bounds)))
        #expect(empty.strokes.isEmpty)

        var paper = PaperMarkup(drawing: source, bounds: bounds)
        let archived = try await paper.dataRepresentation()
        for document in [paper, try PaperMarkup(dataRepresentation: archived)] {
            let restored = try #require(PKDrawing(paperMarkup: document))
            let actual = restored.strokes
            func preserved<Value: Equatable>(_ key: KeyPath<PKStroke, Value>) -> Bool {
                actual.map { stroke in stroke[keyPath: key] } == expected.map { stroke in stroke[keyPath: key] }
            }
            let identity = preserved(\.id) && preserved(\.path.id)
            let geometry = preserved(\.transform) && preserved(\.mask?.cgPath) && preserved(\.maskedPathRanges)
            let rendering = preserved(\.renderGroupID) && preserved(\.renderState) && preserved(\.randomSeed)
            let samePixels = try pixels(of: restored, in: bounds) == reference
            #expect(identity)
            #expect(geometry)
            #expect(rendering)
            #expect(samePixels)
        }

        paper.backgroundColor = .black
        let rejectsBackgroundColor = PKDrawing(paperMarkup: paper) == nil
        #expect(rejectsBackgroundColor)

        paper.backgroundColor = nil
        paper.insertNewShape(configuration: ShapeConfiguration(type: .rectangle), frame: bounds)
        expectNoDifference(paper.subelements.count, strokes.count + 1)
        let rejectsShapes = PKDrawing(paperMarkup: paper) == nil
        #expect(rejectsShapes)
    }
}
