internal import CustomDump
internal import Foundation
internal import Interface
internal import MaterialsLayout
internal import Rendering
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Materials
@testable internal import MaterialsUI

// --- [FIXTURES] ------------------------------------------------------------------------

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

    private func design(at roughness: Double) throws -> MaterialDesign { try library.sheet(.set(sheetRoughness, roughness)) }

    // --- [EDITING]

    @Test func aDeclinedEditKeepsItsTextAndTheCorrectionIsTheOnlyStep() throws {
        let (opening, declined, corrected) = try (design(at: 0.1), design(at: 0.25).text, design(at: 0.5).text)
        let document = HeldDocument(opening)
        document.isLocked = true
        document.editing.text.wrappedValue = declined
        expectNoDifference(document.editing.text.wrappedValue, declined)
        let refusal = try #require(document.editing.refusal(at: MaterialEditing.source) as? RenderingError)
        #expect(refusal.refusal?.reason == .unfit)
        #expect(refusal.refusal?.place == MaterialEditing.source)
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
        let variant = try #require(document.editing.refusal(at: MaterialEditing.variant) as? RenderingError)
        #expect(variant.refusal?.reason == .unknown)
        #expect(variant.refusal?.place == "variants.missing")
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
        let document = try HeldDocument(library.sheet(.follow(sheetRoughness, "across", response: first)))
        let field = document.editing.draft(of: first, at: sheetRoughness, over: 0..<1)
        field.wrappedValue = MaterialResponse.Draft(second, over: 0..<1)
        let shown = try #require(document.history.current.control(at: sheetRoughness)?.following.first).response
        expectNoDifference(shown.knots.map { knot in SIMD2(knot.at, knot.value.x) }, [SIMD2(0, 0.5), SIMD2(1, 0.75)])
        let accepted = document.history
        field.wrappedValue = MaterialResponse.Draft(FieldResponse(knots: [.init(0, 1)]), over: 0..<1)
        #expect(document.history == accepted)
        #expect(document.editing.refusal(at: sheetRoughness) == nil)
    }

    @Test func aResponseWithoutANumberIsRefusedUntilItIsDiscarded() throws {
        let curve = FieldResponse(knots: [.init(0, 0.25), .init(1, 0.75)])
        let document = try HeldDocument(library.sheet(.follow(sheetRoughness, "across", response: curve)))
        let opening = document.history
        document.editing.draft(of: curve, at: sheetRoughness, over: 0..<1).wrappedValue = MaterialResponse.Draft(FieldResponse(knots: [.init(0, Float.nan)]), over: 0..<1)
        #expect((document.editing.refusal(at: sheetRoughness) as? RenderingError) == .unmet(.parameters))
        #expect(document.history == opening)
        document.editing.discard(at: sheetRoughness)
        #expect(document.editing.refusal(at: sheetRoughness) == nil)
        expectNoDifference(document.editing.draft(of: curve, at: sheetRoughness, over: 0..<1).wrappedValue, MaterialResponse.Draft(curve, over: 0..<1))
    }

    // --- [SEARCHES]

    @Test(.temporaryFolder) func aSearchOpensItsOwnEntriesFromTheirFolderAndNoOther() throws {
        let text = try library.sheet().text
        let root = try TemporaryFolder.current.url
        let folders = try ["first", "second"].map { name in
            let folder = root.appending(component: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            return folder
        }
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
        let destination = folder.appending(component: name)
        let refused = await #expect(throws: RenderingError.self) { try await operation.write(delivery, to: destination) }
        #expect(refused?.refusal?.reason == .unsupported)
        #expect(refused?.refusal?.place == destination.path(percentEncoded: false))
        #expect(operation.measured == nil)
        #expect(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).isEmpty)
    }
}

@MainActor @Suite(.gpu, .temporaryFolder) struct MaterialExporterTests {
    @Test func aWrittenFileKeepsItsNameAndLeavesTheFindingsOfItsOwnSize() async throws {
        let design = try MaterialLibrary.built(for: GPU.current.queue).sheet(.set(sheetRoughness, 0.375))
        let operation = MaterialExporter.Operation()
        let delivery = MaterialExporter.Delivery(subject: .design(design, design.compilationRevision), meters: 1, format: .gltf, side: 64)
        let files = try await operation.write(delivery, to: TemporaryFolder.current.url.appending(component: "sheet.GLB"))
        expectNoDifference(files.map(\.lastPathComponent), ["sheet.GLB"])
        #expect(operation.measured?.delivery == delivery)
        let outcomes = try #require(operation.measured?.outcomes)
        let roughness = try #require(outcomes.first { outcome in outcome.property == .specular_roughness })
        #expect(roughness.rule.fidelity == .kept)
        #expect(roughness.rule.as == "metallicRoughnessTexture")
        #expect(operation.progress == nil)
    }
}
