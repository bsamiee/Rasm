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

    @Test(arguments: [false, true]) func aDrawingReadsBackFromItsPaperStrokeByStroke(isStored: Bool) async throws {
        let drawing = try PKDrawing.maskedMarkerStrokes()
        let drawn = PaperMarkup(drawing: drawing, bounds: bounds)
        let paper = try await isStored ? PaperMarkup(dataRepresentation: drawn.dataRepresentation()) : drawn
        let strokes = try #require(PKDrawing(paperMarkup: paper)).strokes
        func expectKept<Value: Equatable>(_ field: KeyPath<PKStroke, Value>) {
            let (read, expected) = (strokes.map { stroke in stroke[keyPath: field] }, drawing.strokes.map { stroke in stroke[keyPath: field] })
            #expect(read == expected, "\(field)")
        }
        expectKept(\.id)
        expectKept(\.ink.inkType)
        expectKept(\.path.id)
        expectKept(\.transform)
        expectKept(\.mask?.cgPath)
        expectKept(\.maskedPathRanges)
        expectKept(\.renderGroupID)
        expectKept(\.renderState)
        expectKept(\.randomSeed)
    }

    @Test func aBlankPaperReadsAsADrawingWithoutStrokes() throws {
        let drawing = try #require(PKDrawing(paperMarkup: PaperMarkup(drawing: PKDrawing(), bounds: bounds)))
        #expect(drawing.strokes.isEmpty)
    }

    @Test func aPaperHoldingMoreThanInkReadsAsNoDrawing() throws {
        let paper = try PaperMarkup(drawing: .maskedMarkerStrokes(), bounds: bounds)
        var colored = paper
        colored.backgroundColor = .black
        #expect(PKDrawing(paperMarkup: colored) == nil)
        var framed = paper
        framed.insertNewShape(configuration: ShapeConfiguration(type: .rectangle), frame: bounds)
        #expect(PKDrawing(paperMarkup: framed) == nil)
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
