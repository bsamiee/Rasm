import AppKit
internal import Canvas
import CoreGraphics
import CustomDump
import Foundation
import PaperKit
import PencilKit
import TestSupport
import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct PaperMarkupTests {
    private let bounds = CGRect(x: 0, y: 0, width: 48, height: 32)

    @Test func paperMarkupPreservesInkIdentityAndAppearance() async throws {
        let source = try PKDrawing.maskedMarkerStrokes()
        let expected = source.strokes
        let blank = PKDrawing()

        let empty = try #require(PKDrawing(paperMarkup: PaperMarkup(drawing: blank, bounds: bounds)))
        #expect(empty.strokes.isEmpty)

        var paper = PaperMarkup(drawing: source, bounds: bounds)
        let archived = try await paper.dataRepresentation()
        try [paper, PaperMarkup(dataRepresentation: archived)].forEach { document in
            let restored = try #require(PKDrawing(paperMarkup: document))
            let actual = restored.strokes
            func preserved<Value: Equatable>(_ key: KeyPath<PKStroke, Value>) -> Bool { actual.map { stroke in stroke[keyPath: key] } == expected.map { stroke in stroke[keyPath: key] } }
            let identity = preserved(\.id) && preserved(\.path.id)
            let geometry = preserved(\.transform) && preserved(\.mask?.cgPath) && preserved(\.maskedPathRanges)
            let rendering = preserved(\.renderGroupID) && preserved(\.renderState) && preserved(\.randomSeed)
            #expect(identity)
            #expect(geometry)
            #expect(rendering)
        }

        paper.backgroundColor = .black
        let rejectsBackgroundColor = PKDrawing(paperMarkup: paper) == nil
        #expect(rejectsBackgroundColor)

        paper.backgroundColor = nil
        paper.insertNewShape(configuration: ShapeConfiguration(type: .rectangle), frame: bounds)
        expectNoDifference(paper.subelements.count, expected.count + 1)
        let rejectsShapes = PKDrawing(paperMarkup: paper) == nil
        #expect(rejectsShapes)
    }
}
