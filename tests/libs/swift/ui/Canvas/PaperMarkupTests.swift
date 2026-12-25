import AppKit
internal import Canvas
import CoreGraphics
import CustomDump
import Foundation
import PaperKit
import PencilKit
import SwiftUI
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
            #expect(preserved(\.id))
            #expect(preserved(\.path.id))
            #expect(preserved(\.transform))
            #expect(preserved(\.mask?.cgPath))
            #expect(preserved(\.maskedPathRanges))
            #expect(preserved(\.renderGroupID))
            #expect(preserved(\.renderState))
            #expect(preserved(\.randomSeed))
        }

        paper.backgroundColor = .black
        #expect(PKDrawing(paperMarkup: paper) == nil)

        paper.backgroundColor = nil
        paper.insertNewShape(configuration: ShapeConfiguration(type: .rectangle), frame: bounds)
        expectNoDifference(paper.subelements.count, expected.count + 1)
        #expect(PKDrawing(paperMarkup: paper) == nil)
    }

    @Test func aFieldTellsItsOwnerWhichValueAnEditReplaces() {
        var asked: [[String]] = []
        let field = EditableField<String, String>(
            id: "name", read: { _ in "newer" },
            { _, expected, proposed, _ in
                asked.append([expected, proposed])
                return proposed
            })
        field.commit("typed", replacing: "older")
        field.binding(fallback: "").wrappedValue = "chosen"
        expectNoDifference(asked, [["older", "typed"], ["newer", "chosen"]])
    }
}
