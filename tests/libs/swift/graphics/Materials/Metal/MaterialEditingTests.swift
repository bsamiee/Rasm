internal import CustomDump
internal import Foundation
internal import Interface
internal import Rendering
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Materials
@testable internal import MaterialsUI

// --- [FIXTURES] ------------------------------------------------------------------------

private let place = "formed[0].roughness"

@MainActor private final class HeldDocument {
    private let session = MaterialEditing.Session()
    var isLocked = false
    var history: History<MaterialDesign>

    init(_ design: MaterialDesign) { history = History(design) }

    var editing: MaterialEditing { MaterialEditing(session: session, history: Binding(get: { self.history }, set: { next in self.history = self.isLocked ? self.history : next })) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct MaterialEditingTests {
    private let library: MaterialLibrary

    init() throws { library = try .built() }

    private func design(at roughness: Double) throws -> MaterialDesign { try library.sheet(.set(place, roughness)) }

    // --- [EDITING]

    @Test func aDeclinedEditKeepsItsTextAndTheCorrectionIsTheOnlyStep() throws {
        let (opening, declined, corrected) = try (design(at: 0.1), design(at: 0.25).text, design(at: 0.5).text)
        let document = HeldDocument(opening)
        document.isLocked = true
        document.editing.text.wrappedValue = declined
        expectNoDifference(document.editing.text.wrappedValue, declined)
        #expect(document.editing.refusal(at: MaterialEditing.source) != nil)
        #expect(document.history.current === opening)
        document.isLocked = false
        document.editing.text.wrappedValue = corrected
        #expect(document.editing.refusal(at: MaterialEditing.source) == nil)
        expectNoDifference(document.history.current.text, corrected)
        document.history.undo()
        #expect(document.history.current === opening)
        #expect(!document.history.canUndo)
    }

    @Test func aRefusedDraftAndVariantLeaveEveryStepAndTheNextTypingIsOne() throws {
        let document = try HeldDocument(design(at: 0.1))
        try [0.2, 0.3].forEach { level in document.history.commit(try design(at: level)) }
        document.history.undo()
        let held = document.history
        document.editing.text.wrappedValue = "{"
        document.editing.select("missing")
        expectNoDifference(document.editing.text.wrappedValue, "{")
        #expect(document.editing.refusal(at: MaterialEditing.variant) != nil)
        #expect(document.history == held)
        #expect(document.history.canRedo)
        let typed = try [0.4, 0.5].map { level in try design(at: level).text }
        typed.forEach { text in document.editing.text.wrappedValue = text }
        expectNoDifference(document.history.current.text, typed[1])
        document.history.undo()
        #expect(document.history.current === held.current)
    }

    @Test func aResponseDraftedOnAnEarlierDesignChangesNothing() throws {
        let (first, second) = (FieldResponse(knots: [.init(0, 0.25), .init(1, 0.75)]), FieldResponse(knots: [.init(0, 0.5), .init(1, 0.75)]))
        let document = try HeldDocument(library.sheet(.follow(place, "across", response: first)))
        let field = document.editing.draft(of: first, at: place, over: 0..<1)
        field.wrappedValue = MaterialResponse.Draft(second, over: 0..<1)
        let shown = try #require(document.history.current.control(at: place)?.following.first).response
        expectNoDifference(shown.knots.map { knot in SIMD2(knot.at, knot.value.x) }, [SIMD2(0, 0.5), SIMD2(1, 0.75)])
        let accepted = document.history
        field.wrappedValue = MaterialResponse.Draft(FieldResponse(knots: [.init(0, 1)]), over: 0..<1)
        #expect(document.history == accepted)
        #expect(document.editing.refusal(at: place) == nil)
    }

    @Test func aResponseWithoutANumberIsRefusedUntilItIsDiscarded() throws {
        let curve = FieldResponse(knots: [.init(0, 0.25), .init(1, 0.75)])
        let document = try HeldDocument(library.sheet(.follow(place, "across", response: curve)))
        let opening = document.history
        document.editing.draft(of: curve, at: place, over: 0..<1).wrappedValue = MaterialResponse.Draft(FieldResponse(knots: [.init(0, Float.nan)]), over: 0..<1)
        #expect(document.editing.refusal(at: place) != nil)
        #expect(document.history == opening)
        document.editing.discard(at: place)
        #expect(document.editing.refusal(at: place) == nil)
        expectNoDifference(document.editing.draft(of: curve, at: place, over: 0..<1).wrappedValue, MaterialResponse.Draft(curve, over: 0..<1))
    }

    // --- [SEARCHES]

    @Test func aSearchOpensItsOwnEntriesFromTheirFolderAndNoOther() throws {
        let text = try library.sheet().text
        let folders = ["first", "second"].map { name in URL(filePath: "/materials/\(name)", directoryHint: .isDirectory) }
        let searches = try folders.map { folder in try MaterialSearch(of: library, beside: [MaterialSearch.Entry("Zephyr", design: text, directory: folder)]) }
        let matches = try searches.map { search in try #require(search.matches("Zephyr").first { match in match.origin == .entry(0) }) }
        let opened = try zip(searches, matches).map { search, match in try search.design(of: match)?.directory }
        expectNoDifference(opened, folders)
        #expect(throws: RenderingError.unmet(.parameters)) { try searches[0].design(of: matches[1]) }
    }

    // --- [DELIVERY]

    @Test(.temporaryFolder, arguments: [(.gltf, "sheet.usdz"), (.usd, "sheet.usd"), (.properties, "sheet")] as [(MaterialFormat, String)]) func aFileOfAnotherFormatIsRefusedBeforeAnythingIsMade(
        format: MaterialFormat, name: String
    ) async throws {
        let folder = try TemporaryFolder.current.url
        let operation = MaterialExporter.Operation()
        let delivery = try MaterialExporter.Delivery(subject: .design(library.sheet(), nil), meters: nil, format: format, side: 64)
        let refused = await #expect(throws: RenderingError.self) { try await operation.write(delivery, to: folder.appending(component: name)) }
        #expect(refused?.refusal?.reason == .unsupported)
        #expect(operation.measured == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(component: name).path(percentEncoded: false)))
    }
}

@MainActor @Suite(.gpu, .temporaryFolder) struct MaterialExporterTests {
    @Test func aWrittenFileKeepsItsNameAndLeavesTheFindingsOfItsOwnSize() async throws {
        let design = try MaterialLibrary.built(for: GPU.current.queue).sheet()
        let operation = MaterialExporter.Operation()
        let delivery = MaterialExporter.Delivery(subject: .design(design, design.compilationRevision), meters: 1, format: .gltf, side: 64)
        let files = try await operation.write(delivery, to: TemporaryFolder.current.url.appending(component: "sheet.GLB"))
        expectNoDifference(files.map(\.lastPathComponent), ["sheet.GLB"])
        #expect(operation.measured?.delivery == delivery)
        #expect(operation.measured?.outcomes?.isEmpty == false)
        #expect(operation.progress == nil)
    }
}
