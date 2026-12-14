import AppKit
internal import Canvas
import CoreGraphics
import CustomDump
import Foundation
import PaperKit
import PencilKit
import TestSupport
import Testing
import TestingSupport

// --- [SUITE] ---------------------------------------------------------------------------

@Suite("PaperMarkup Round-Trip", .enabled(if: Bundle.main.bundleIdentifier != nil, "PencilKit PKReplicaManager requires a bundled test host with CFBundleIdentifier")) @MainActor
struct PaperMarkupTests {
    private func pixels(of drawing: PKDrawing, in bounds: CGRect) throws -> Data {
        let nsImage = drawing.image(from: bounds, scale: 1)
        let cgImage = try #require(unsafe nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let data = try #require(cgImage.dataProvider?.data)
        return data as Data
    }

    private let bounds = CGRect(x: 0, y: 0, width: 48, height: 32)

    private func ink() throws -> PKDrawing {
        let mask = NSBezierPath(rect: CGRect(x: 2, y: 0, width: 15, height: 24))
        mask.appendRect(CGRect(x: 24, y: 0, width: 15, height: 24))
        let ink = PKInk(.marker, color: .blue)
        let group = UUID()
        let points = [5, 18, 35].enumerated().map { index, x in
            PKStrokePoint(location: CGPoint(x: x, y: 12), timeOffset: Double(index) / 10, size: CGSize(width: 5, height: 5), opacity: 0.6, force: 0.8, azimuth: 0, altitude: .pi / 2)
        }
        let path = PKStrokePath(controlPoints: points, creationDate: .testEpoch)
        let strokes = [UInt32(20), 21].enumerated().map { index, seed in
            PKStroke(
                ink: ink, path: path, transform: CGAffineTransform(translationX: CGFloat(index + 1), y: 3), mask: mask, randomSeed: seed, id: UUID(), renderGroupID: group,
                renderState: .init(grainOffset: CGPoint(x: 2, y: 5)))
        }

        return try PKDrawing(data: PKDrawing(strokes: strokes).dataRepresentation())
    }

    @Test("PaperMarkup preserves rendered ink pixels", .metal4) func paperMarkupPreservesPixels() async throws {
        let source = try ink()
        let reference = try pixels(of: source, in: bounds)
        #expect(try pixels(of: PKDrawing(), in: bounds) != reference)
        let paper = PaperMarkup(drawing: source, bounds: bounds)
        let archived = try await paper.dataRepresentation()
        try [paper, PaperMarkup(dataRepresentation: archived)].forEach { document in
            let restored = try #require(PKDrawing(paperMarkup: document))
            #expect(try pixels(of: restored, in: bounds) == reference)
        }
    }

    @Test("PaperMarkup preserves ink identity, geometry and rendering state") func paperMarkupPreservesInkIdentityAndAppearance() async throws {
        let source = try ink()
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
