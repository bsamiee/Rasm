internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Materials
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import MaterialsUI

// --- [TESTS] ---------------------------------------------------------------------------

struct MaterialsUITests {

    // --- [INSPECTOR]

    @MainActor @Test func anAboveWhiteChannelDoesNotAuthorAHeadroomTagOrReplaceCoverage() {
        let pigment = MaterialWell.pigment([2, 0.5, 0.25, 0.125])
        #expect(pigment.headroom == nil)
        expectNoDifference([pigment.linearRed, pigment.linearGreen, pigment.linearBlue, pigment.opacity], [2, 0.5, 0.25, 1])
    }

    // --- [PICKER]

    @MainActor @Test func onlyTheActiveQueryCanPublishItsSelectionHoverOrOpenResult() {
        let (previous, current) = (UUID(), UUID())
        let row = MaterialResults.Row(results: current, index: 0)
        let other = MaterialResults.Row(results: previous, index: 0)
        let (a, b) = (NSObject(), NSObject())
        let (first, second) = (ObjectIdentifier(a), ObjectIdentifier(b))
        #expect(!other.accepts(first, in: current, selected: first))
        #expect(!row.accepts(first, in: current, selected: second))
        #expect(row.accepts(first, in: current, selected: second, hovered: first))
        #expect(!row.accepts(first, in: current, selected: nil))
        #expect(row.accepts(second, in: current, selected: second))
        #expect(!row.accepts(second, in: nil, selected: second))
    }

    // --- [EXPORT]

    @Test(.temporaryFolder, arguments: MaterialFormat.Container.allCases) func confirmedNamesKeepTheirSpelling(container: MaterialFormat.Container) throws {
        let root = try TemporaryFolder.current.url
        let destination = MaterialExporter.Destination(stem: "Oak", container: container)
        let typed = root.appending(component: "Oak." + container.rawValue.uppercased())
        let target = destination.url(in: destination.usesFolder ? root : typed)
        let output = MaterialExporter.Output.document(container.format)
        try output.require(target, at: destination)
        #expect(target == (destination.usesFolder ? root.appending(component: destination.name) : typed))
    }

    @Test(.temporaryFolder, arguments: ["Oak.usdz", "Oak.usd", "Oak"]) func anotherSuffixIsRefusedBeforePreparingAnExport(name: String) throws {
        let url = try TemporaryFolder.current.url.appending(component: name)
        let refused = try #require(throws: RenderingError.self) { try MaterialExporter.Output.document(.gltf).require(url, at: nil) }
        #expect(refused.refusal?.reason == .unsupported)
        #expect(refused.refusal?.place == url.path(percentEncoded: false))
    }

    @MainActor @Test func cancellingAChooserAndAbortingItNeverStartAWriter() {
        let operation = MaterialExporter.Operation()
        let destination = MaterialExporter.Destination(stem: "Oak", container: .glb)
        var reports: [Result<[URL], RenderingError>] = []
        [NSApplication.ModalResponse.cancel, .abort].forEach { answer in
            operation.answer(
                answer, selected: nil, at: destination, of: nil,
                writing: { _ in
                    Issue.record("Unexpected export")
                    return []
                }, reporting: { reports.append($0) })
            #expect(!operation.isActive)
            #expect(operation.receipt == nil)
        }
        #expect(reports.count == 1)
        #expect(reports.first.map { result in (try? result.get()) == nil } == true)
    }

    @MainActor @Test(.temporaryFolder) func replacingTheEditorCannotRedirectOrCancelTheOriginalReceipt() async throws {
        let operation = MaterialExporter.Operation()
        let root = try TemporaryFolder.current.url
        var reports: [Result<[URL], RenderingError>] = []
        func start(_ variant: String) throws -> (Task<Void, Never>, URL) {
            let destination = MaterialExporter.Destination(stem: variant, container: .glb)
            let file = root.appending(component: destination.name)
            operation.answer(
                .OK, selected: file, at: destination, of: variant,
                writing: { url async throws(RenderingError) in
                    let outcome: Result<[URL], RenderingError> = Task.isCancelled ? .failure(.cancelled) : .success([url])
                    return try outcome.get()
                }, reporting: { reports.append($0) })
            return (try #require(operation.job), file)
        }
        let (first, waxed) = try start("Waxed")
        operation.detach()
        #expect(operation.progress == nil)
        await first.value
        #expect(operation.receipt?.variant == "Waxed")
        #expect(operation.receipt?.destination == waxed)
        #expect(operation.receipt?.outcome == .success([waxed]))
        let (second, raw) = try start("Raw")
        operation.cancel()
        await second.value
        #expect(!operation.isActive)
        #expect(operation.progress == nil)
        #expect(operation.receipt?.variant == "Raw")
        #expect(operation.receipt?.destination == raw)
        #expect(operation.receipt?.outcome == .failure(.cancelled))
        #expect(reports == [.success([waxed]), .failure(.cancelled)])
    }

    // --- [RESPONSE]

    @Test func aResponseForThreeLanesKeepsItsMeasureAndOnlyItsLocalValues() {
        let stated = FieldResponse(knots: [.init(0.75, SIMD4(7, 8, 9, 10)), .init(0.25, SIMD4(1, 2, 3, 4))], blend: .linear, measure: .area)
        let edited = MaterialResponse.Draft(stated, over: 1..<4).response
        let expected = FieldResponse(knots: [.init(0.25, SIMD4(1, 2, 3, 0)), .init(0.75, SIMD4(7, 8, 9, 0))], blend: .linear, measure: .area)
        expectNoDifference(edited, expected)
    }

    @Test(arguments: [0..<1, 1..<2]) func knotsAtOnePlaceKeepTheOrderTheyWereStatedIn(lanes: Range<Int>) {
        let stated = FieldResponse(knots: [.init(1, 4), .init(0.5, 2), .init(0, 1), .init(0.5, 3)])
        let response = MaterialResponse.Draft(stated, over: lanes).response
        expectNoDifference(response.knots.map(\.at), [0, 0.5, 0.5, 1])
        expectNoDifference(response.knots.map(\.value.x), [1, 2, 3, 4])
    }

    @Test(arguments: [-1..<1, 1..<1, 1..<5]) func aDraftRejectsLanesOutsideItsVector(lanes: Range<Int>) {
        let response = FieldResponse(knots: [.init(0, 1)])
        #expect(!MaterialResponse.Draft(response, over: lanes).isFinite)
    }

    @Test(arguments: [(1, true), (.nan, false), (.infinity, false)] as [(Float, Bool)]) func aDraftHoldsOnlyNumbersAResponseCanStore(value: Float, isFinite: Bool) {
        #expect(MaterialResponse.Draft(FieldResponse(knots: [.init(0, value)]), over: 0..<1).isFinite == isFinite)
    }

    // --- [PREVIEW]

    @MainActor
    @Test(
        arguments: [
            (CGSize(width: 1_001, height: 500), 3, 8_192, SIMD2(999, 500)), (CGSize(width: 1_001, height: 2_000), 3, 998, SIMD2(996, 998)), (CGSize(width: 2, height: 500), 3, 8_192, nil),
            (CGSize(width: 100, height: 0.5), 1, 8_192, nil), (CGSize(width: 100, height: 100), 0, 8_192, nil), (CGSize(width: CGFloat.infinity, height: 100), 1, 8_192, nil),
            (CGSize(width: 12, height: 8), 4, 3, nil), (CGSize(width: 12, height: 8), 4, 4, SIMD2(4, 4)), (CGSize(width: 12, height: CGFloat.nan), 4, 4, nil)
        ] as [(CGSize, Int, Int, SIMD2<Int>?)]) func aContactSheetGivesEachViewTheSameWholePixels(size: CGSize, views: Int, limit: Int, pixels: SIMD2<Int>?)
    { expectNoDifference(MaterialPreview.fitted(size, of: views, within: limit), pixels) }
}
