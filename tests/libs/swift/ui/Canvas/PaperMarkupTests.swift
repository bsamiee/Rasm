internal import AppKit
internal import CoreGraphics
internal import Foundation
internal import PaperKit
internal import PencilKit
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Canvas

// --- [FIXTURES] ------------------------------------------------------------------------

private let bounds = CGRect(x: 0, y: 0, width: 48, height: 32)

extension PaperMarkupEditor {
    fileprivate func present(_ canvas: PaperMarkupCanvas, editing: Bool = true) throws -> PaperMarkupViewController {
        var environment = EnvironmentValues()
        environment.isEnabled = editing
        update(canvas, environment: environment, transaction: Transaction())
        let papers = children.compactMap { $0 as? PaperMarkupViewController }
        try #require(papers.count == 1)
        return try #require(papers.first)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct PaperMarkupTests {
    @Test(arguments: [false, true]) func aDrawingReadsBackFromItsPaperStrokeByStroke(isStored: Bool) async throws {
        let drawing = try PKDrawing.maskedMarkerStrokes()
        let drawn = PaperMarkup(drawing: drawing, bounds: bounds)
        let paper = try await isStored ? PaperMarkup(dataRepresentation: drawn.dataRepresentation()) : drawn
        let strokes = try #require(PKDrawing(paperMarkup: paper)).strokes
        func expectKept<Value: Equatable>(_ field: KeyPath<PKStroke, Value>, at location: SourceLocation = #Testing::sourceLocation) {
            let (read, expected) = (strokes.map { stroke in stroke[keyPath: field] }, drawing.strokes.map { stroke in stroke[keyPath: field] })
            #expect(read == expected, "\(field)", sourceLocation: location)
        }
        expectKept(\.id)
        expectKept(\.ink.inkType)
        expectKept(\.ink.color)
        #expect(strokes.map(\.ink.inkType) == [.marker, .marker])
        let group = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
        #expect(strokes.map(\.renderGroupID) == [group, group])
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

@MainActor final class PaperMarkupEditingTests {
    private let editor = PaperMarkupEditor()

    isolated deinit { editor.detach() }

    @Test(arguments: [2, 1, 0]) func aNativeProposalReflectsWhatTheBindingKept(accepted: Int) throws {
        var held = PaperMarkup(bounds: bounds)
        var proposed = held
        let drawing = try PKDrawing.maskedMarkerStrokes()
        proposed.append(contentsOf: drawing)
        var writes: [PaperMarkup] = []
        let binding = Binding(
            get: { held },
            set: { next in
                writes.append(next)
                let strokes = PKDrawing(paperMarkup: next)?.strokes ?? []
                held.append(contentsOf: PKDrawing(strokes: Array(strokes.prefix(accepted))))
            })
        let canvas = PaperMarkupCanvas(binding)
        let paper = try editor.present(canvas)
        paper.delegate = nil
        paper.markup = proposed
        editor.paperMarkupViewControllerDidChangeMarkup(paper)
        #expect(writes == [proposed])
        let refreshed = try editor.present(canvas)
        #expect(refreshed === paper)
        #expect(refreshed.markup == held)
        #expect(held.subelements.count == accepted)
        #expect(writes.count == 1)
    }

    @Test func clearingTheNativeDocumentRestoresTheHeldMarkup() throws {
        let held = try PaperMarkup(drawing: PKDrawing.maskedMarkerStrokes(), bounds: bounds)
        var writes = 0
        let canvas = PaperMarkupCanvas(Binding(get: { held }, set: { _ in writes += 1 }))
        let paper = try editor.present(canvas)
        paper.delegate = nil
        paper.markup = nil
        editor.paperMarkupViewControllerDidChangeMarkup(paper)
        let restored = try editor.present(canvas)
        #expect(restored.markup == held)
        #expect(writes == 0)
    }

    @Test func vetoedAndRefusedAnchorsNeverReportAMove() throws {
        let markup = PaperMarkup(bounds: bounds)
        let pin = MarkupAdornment(anchor: .canvas(location: CGPoint(x: 2, y: 5)))
        let moved = MarkupAdornment.Anchor.canvas(location: CGPoint(x: 8, y: 9))
        var proposals: [MarkupAdornment.Anchor] = []
        var events: [PaperMarkupAdornmentEvent] = []
        let pins = Binding(get: { [pin] }, set: { next in proposals.append(contentsOf: next.map(\.anchor)) })
        let canvas = PaperMarkupCanvas(
            .constant(markup), adornments: pins, adornmentAnchor: { _, _ in nil },
            onAdornment: { event, _ in
                events.append(event)
                return nil
            })
        let paper = try editor.present(canvas)
        let veto = editor.paperMarkupViewController(paper, willUpdateAdornmentWithID: pin.id, toProposedAnchor: moved)
        #expect(veto == nil)
        #expect(proposals.isEmpty)
        let allowed = PaperMarkupCanvas(.constant(markup), adornments: pins, onAdornment: canvas.onAdornment)
        let current = try editor.present(allowed)
        let approved = editor.paperMarkupViewController(current, willUpdateAdornmentWithID: pin.id, toProposedAnchor: moved)
        #expect(approved == moved)
        editor.paperMarkupViewController(current, didUpdateAdornmentWithID: pin.id, toAnchor: moved)
        #expect(proposals == [moved])
        #expect(events.isEmpty)
        #expect(current.adornments == [pin])
    }

    @Test(arguments: [false, true]) func replacingTheDocumentRetiresEvenAReusedAdornmentID(duringInitialScroll: Bool) throws {
        let pin = MarkupAdornment(anchor: .canvas(location: .zero))
        let destination = MarkupAdornment.Anchor.canvas(location: CGPoint(x: 8, y: 9))
        var held = PaperMarkup(bounds: bounds)
        let replacement = PaperMarkup(bounds: bounds)
        var events: [PaperMarkupAdornmentEvent] = []
        let canvas = PaperMarkupCanvas(
            Binding(get: { held }, set: { held = $0 }), configureInitialScroll: duringInitialScroll ? { @MainActor _ in held = replacement } : nil, adornments: .constant([pin]),
            adornmentAnchor: duringInitialScroll
                ? nil
                : { @MainActor _, anchor in
                    held = replacement
                    return anchor
                },
            onAdornment: { event, _ in
                events.append(event)
                return nil
            })
        let previous = try editor.present(canvas)
        let approved = editor.paperMarkupViewController(previous, willUpdateAdornmentWithID: pin.id, toProposedAnchor: destination)
        #expect(approved == nil)
        let current = try editor.present(canvas)
        #expect(previous !== current)
        #expect(previous.delegate == nil)
        editor.paperMarkupViewController(previous, didTapAdornmentWithID: pin.id)
        editor.paperMarkupViewController(previous, didUpdateAdornmentWithID: pin.id, toAnchor: destination)
        #expect(events.isEmpty)
        editor.paperMarkupViewController(current, didTapAdornmentWithID: pin.id)
        let taps = events.compactMap { event -> UUID? in
            switch event {
            case .tapped(let id): id
            case .moved: nil
            }
        }
        #expect(taps == [pin.id])
        #expect(events.count == 1)
        #expect(current.markup == replacement)
    }

    @Test func changingFeaturesKeepsTheSelectionAndRestoresNativeZoomLimits() throws {
        let held = try PaperMarkup(drawing: PKDrawing.maskedMarkerStrokes(), bounds: bounds)
        let id = try #require(held.subelements.ids.first)
        var features = FeatureSet.latest
        features.colorMaximumLinearExposure = 3
        let standard = PaperMarkupCanvas(.constant(held), features: features, maximumLinearExposure: 2)
        let first = try editor.present(standard)
        let native = first.zoomRange
        #expect(first.supportedFeatureSet.colorMaximumLinearExposure == 2)
        let restricted = try editor.present(PaperMarkupCanvas(.constant(held), features: features, maximumLinearExposure: 2, zoomRange: 1...3))
        #expect(restricted === first)
        #expect(restricted.zoomRange == 1...3)
        restricted.selection = [id]
        let reset = try editor.present(standard)
        #expect(reset.zoomRange == native)
        let replacement = try editor.present(PaperMarkupCanvas(.constant(held), features: features, maximumLinearExposure: 1), editing: false)
        #expect(replacement !== first)
        #expect(replacement.supportedFeatureSet.colorMaximumLinearExposure == 1)
        #expect(replacement.selection == [id])
        #expect(!replacement.isEditable)
        #expect(replacement.delegate === editor)
    }
}
