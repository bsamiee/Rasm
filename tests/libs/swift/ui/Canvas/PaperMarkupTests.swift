internal import AppKit
internal import Canvas
internal import CoreGraphics
internal import Foundation
internal import PaperKit
internal import PencilKit
internal import TestSupport
internal import Testing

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
        #expect(strokes.map(\.renderState?.grainOffset) == [CGPoint(x: 2, y: 5), CGPoint(x: 2, y: 5)])
        #expect(strokes.map(\.randomSeed) == [20, 21])
    }

    @Test func aBlankPaperReadsAsADrawingWithoutStrokes() throws {
        let drawing = try #require(PKDrawing(paperMarkup: PaperMarkup(drawing: PKDrawing(), bounds: bounds)))
        #expect(drawing.strokes.isEmpty)
    }

    @Test func aPaperHoldingMoreThanInkReadsAsNoDrawing() throws {
        let drawing = try PKDrawing.maskedMarkerStrokes()
        let paper = PaperMarkup(drawing: drawing, bounds: bounds)
        var colored = paper
        colored.backgroundColor = .black
        #expect(PKDrawing(paperMarkup: colored) == nil)
        var framed = paper
        framed.insertNewShape(configuration: ShapeConfiguration(type: .rectangle), frame: bounds)
        #expect(PKDrawing(paperMarkup: framed) == nil)
        var leadingShape = PaperMarkup(bounds: bounds)
        leadingShape.insertNewShape(configuration: ShapeConfiguration(type: .rectangle), frame: bounds)
        leadingShape.subelements.append(contentsOf: drawing.strokes.map { stroke in stroke as any Markup })
        #expect(PKDrawing(paperMarkup: leadingShape) == nil)
    }
}
