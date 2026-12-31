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

    private func pixels(of drawing: PKDrawing, in bounds: CGRect) throws -> Data {
        let nsImage = drawing.image(from: bounds, scale: 1)
        let cgImage = try #require(unsafe nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let data = try #require(cgImage.dataProvider?.data)
        return data as Data
    }

    @Test func paperMarkupPreservesPixels() async throws {
        let source = try PKDrawing.maskedMarkerStrokes()
        let reference = try pixels(of: source, in: bounds)
        #expect(try pixels(of: PKDrawing(), in: bounds) != reference)
        let paper = PaperMarkup(drawing: source, bounds: bounds)
        let archived = try await paper.dataRepresentation()
        try [paper, PaperMarkup(dataRepresentation: archived)].forEach { document in
            let restored = try #require(PKDrawing(paperMarkup: document))
            #expect(try pixels(of: restored, in: bounds) == reference)
        }
    }
}
