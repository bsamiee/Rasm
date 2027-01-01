internal import AsyncAlgorithms
internal import CasePathsCore
internal import Color
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Files
internal import Foundation
internal import Observation
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let surface = PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.1, 0.12, 0.15))

@MainActor @Observable private final class Previews {
    var count = 0
    var mounted = 0
}

private struct PreviewStack: View {
    let previews: Previews
    let session: ThemeEditorSession

    var body: some View { VStack { ForEach(0..<previews.count, id: \.self) { _ in Color.clear.themeDocument(session).onAppear { previews.mounted += 1 }.onDisappear { previews.mounted -= 1 } } } }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ThemeDocumentTests {
    @Test func aThemeTakesWhatItLeavesOutFromItsNearestParent() throws {
        let root = ThemeDocument(name: "Root", metrics: MetricsOverride(density: .compact, itemSpacing: 6, contentPadding: 9, radii: [.card: 4, .panel: 8]))
        let branch = ThemeDocument(name: "Branch", parent: root.id, metrics: MetricsOverride(contentPadding: 14, radii: [.panel: 0]))
        let leaf = ThemeDocument(name: "Leaf", parent: branch.id, colors: [.dark: [.surface: surface]])
        let themes = [root.id: root, branch.id: branch]
        let theme = try leaf.resolve { themes[$0] }.applying(to: .default)
        expectNoDifference([theme.spacing.item, theme.spacing.contentPadding, theme.spacing.section], [6, 14, SpacingScale.compact.section])
        expectNoDifference(theme.radii, CornerRadii(control: 5, card: 4, panel: 0, sheet: 14))
    }

    @Test func aStoredThemeReadsBackWhole() throws {
        let document = ThemeDocument(
            name: "Paper", parent: UUID(), variant: .tonal,
            metrics: MetricsOverride(density: .comfortable, radii: [.control: 10, .panel: 24], shadows: [.raised: [Elevation.Shadow(radius: 8, xOffset: 4, yOffset: 4, opacity: 0.2)], .modal: []]),
            typography: Typography(styles: [.code: .init(face: .custom(postScriptName: "Menlo-Regular"))]))
        expectNoDifference(try JSONDecoder().decode(ThemeDocument.self, from: document.encoded()), document)
        let colored = ThemeDocument(name: "Ink", colors: [.dark: [.surface: surface]])
        let stored = try #require(try JSONDecoder().decode(ThemeDocument.self, from: colored.encoded()).colors[.dark]?[.surface])
        #expect(stored.deltaE(to: surface) < 1e-4)
    }

    @Test(arguments: [-4, .nan, .infinity] as [CGFloat]) func aLengthNoThemeCanUseIsLeftOutOfTheFile(length: CGFloat) throws {
        let document = ThemeDocument(name: "Paper", metrics: MetricsOverride(density: .compact, itemSpacing: length, radii: [.card: length]))
        expectNoDifference(try JSONDecoder().decode(ThemeDocument.self, from: document.encoded()).metrics, MetricsOverride(density: .compact))
    }

    @Test(arguments: [1, 3]) func aThemeThatDescendsFromItselfIsRefused(length: Int) {
        let ids = (0..<length).map { _ in UUID() }
        let ring = Dictionary(uniqueKeysWithValues: ids.enumerated().map { index, id in (id, ThemeDocument(name: "Theme", id: id, parent: ids[(index + 1) % length])) })
        let error = #expect(throws: InterfaceError.self) { try #require(ring[ids[0]]).resolve { ring[$0] } }
        expectNoDifference(error?[case: \.inheritanceCycle].map { cycle in [cycle.document, cycle.ancestor] }, [ids[length - 1], ids[0]])
    }

    @Test func aMissingParentIsNamed() {
        let parent = UUID()
        let child = ThemeDocument(name: "Child", parent: parent)
        let error = #expect(throws: InterfaceError.self) { try child.resolve { _ in nil } }
        expectNoDifference(error?[case: \.missingParent].map { missing in [missing.document, missing.parent] }, [child.id, parent])
    }

    @Test(arguments: [#""schemaVersion":1,"name":"Bad","colors":{},"unexpected":true"#, #""schemaVersion":99,"name":"Future""#, #""schemaVersion":1,"name":"   ""#])
    func storedThemesRefuseWhatThisVersionCannotKeep(fields: String) {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ThemeDocument.self, from: Data(#"{"id":"00000000-0000-0000-0000-000000000010",\#(fields)}"#.utf8)) }
    }

    @Test func aChangedSeedLeavesTheOthersToTheParent() throws {
        let (red, green, blue) = (
            PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.8, 0.2, 0.2)), PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.2, 0.6, 0.3)), PerceptualColor(gamut: .sRGB, encoded: SIMD3(0.2, 0.3, 0.8))
        )
        let parent = ThemeDocument(name: "Parent", seeds: [.accent: red, .success: green])
        let child = ThemeDocument(name: "Child", parent: parent.id, seeds: [.accent: blue])
        let themes = [parent.id: parent]
        let resolved = try child.resolve { themes[$0] }
        expectNoDifference(resolved.document.seeds, [.accent: blue, .success: green])
        expectNoDifference(resolved.solvedPalette?.standardScheme.configuration.seeds.success, green)
        expectNoDifference(try JSONDecoder().decode(ThemeDocument.self, from: child.encoded()).seeds, [.accent: blue])
    }

    @MainActor @Test(.temporaryFolder) func undoOfTheWindowTakesBackAnEditOfATheme() throws {
        let undoManager = UndoManager()
        let session = try ThemeEditorSession(.document(ThemeDocument(name: "Paper")), in: ThemeStore(directory: TemporaryFolder.current.url))
        session.edit(undoManager: undoManager) { $0.name = "Ink" }
        expectNoDifference(session.draft.name, "Ink")
        undoManager.undo()
        expectNoDifference(session.draft.name, "Paper")
        undoManager.redo()
        expectNoDifference(session.draft.name, "Ink")
    }
}

@Suite(.temporaryFolder) struct ThemeStoreTests {
    private let folder: URL
    private let store: ThemeStore
    private let studio = ThemeDocument(name: "Studio")

    init() throws {
        folder = try TemporaryFolder.current.url.appending(component: "Themes")
        store = ThemeStore(directory: folder) { file throws(FileError) in try FileError.catching { try FileManager.default.removeItem(at: file) } }
    }

    // --- [SESSION]

    @MainActor @Test(.timeLimit(.minutes(1))) func aSessionFollowsItsDraftWhileAnyPreviewOfItStands() async {
        let (previews, session) = (Previews(), ThemeEditorSession(.document(ThemeDocument(name: "Paper")), in: store))
        await Offscreen().withWindow(PreviewStack(previews: previews, session: session), size: CGSize(width: 200, height: 100)) { window in
            @MainActor func mount(_ count: Int) async -> Bool {
                previews.count = count
                window.layoutIfNeeded()
                return await Observations { previews.mounted == count }.contains(true)
            }
            @MainActor func follows(_ name: String) async -> Bool {
                session.edit { theme in theme.name = name }
                return await Observations { session.checkedPreview?.source.name == name }.contains(true)
            }
            let followed = [await mount(2), await follows("Two"), await mount(1), await follows("One"), await mount(0), await mount(1), await follows("Again")]
            expectNoDifference(followed, Array(repeating: true, count: 7))
        }
    }

    // --- [STORE]

    @Test func importingTheSameThemeTwicePreservesBothCopies() async throws {
        let source = folder.deletingLastPathComponent().appending(component: "Calm.json")
        let theme = ThemeDocument(name: "Calm")
        try theme.encoded().write(to: source)
        let first = try #require(try await store.add(contentsOf: [source]).first)
        let original = try Data(contentsOf: first.file)
        let damaged = folder.appending(component: "damaged.txt")
        try Data("{".utf8).write(to: damaged)
        let refused = await #expect(throws: InterfaceError.self) { try await store.add(contentsOf: [damaged, source]) }
        expectNoDifference(refused?[case: \.decoding]?.0, damaged)
        let catalog = try await store.read()
        expectNoDifference(catalog.entries.values.map(\.document.name).sorted(), ["Calm", "Calm 2"])
        expectNoDifference(try Data(contentsOf: first.file), original)
        expectNoDifference(catalog.entries[theme.id]?.document, theme)
        expectNoDifference(catalog.entries.count, 2)
    }

    @Test func ofTwoWritersOfOneThemeTheSecondIsRefused() async throws {
        let saved = try await store.save(studio)
        try await store.save(ThemeDocument(name: "First", id: studio.id), replacing: saved)
        let stale = await #expect(throws: InterfaceError.self) { try await store.save(ThemeDocument(name: "Second", id: studio.id), replacing: saved) }
        expectNoDifference(stale?[case: \.staleDocument], studio.id)
        let kept = try #require(try await store.read().entries[studio.id])
        expectNoDifference(kept.document.name, "First")
        let other = ThemeDocument(name: "Other")
        let mismatched = await #expect(throws: InterfaceError.self) { try await store.save(other, replacing: kept) }
        expectNoDifference(mismatched?[case: \.mismatchedReplacement].map { pair in [pair.original, pair.replacement] }, [studio.id, other.id])
    }

    @Test func aThemeFollowsAChangeOfItsParentAlone() async throws {
        var parent = ThemeDocument(name: "Parent", metrics: MetricsOverride(itemSpacing: 4))
        let child = ThemeDocument(name: "Child", parent: parent.id)
        let original = try await store.save(parent)
        try await store.save(child)
        parent.metrics?.itemSpacing = 9
        try await store.save(parent, replacing: original)
        let themes = try await store.read().themes
        expectNoDifference(themes[child.id]?.document.metrics?.itemSpacing, 9)
    }

    @Test func twoFilesOfOneThemeAreAnIssueOnBoth() async throws {
        let saved = try await store.save(studio)
        try FileManager.default.copyItem(at: saved.file, to: folder.appending(component: "copy.json"))
        let catalog = try await store.read()
        expectNoDifference(Set(catalog.issues.map(\.file.lastPathComponent)), [saved.file.lastPathComponent, "copy.json"])
        expectNoDifference(catalog.issues.map { $0.error[case: \.duplicateDocument] }, [studio.id, studio.id])
        let refused = await #expect(throws: InterfaceError.self) { try await store.save(ThemeDocument(name: "Third", id: studio.id)) }
        expectNoDifference(refused?[case: \.duplicateDocument], studio.id)
    }

    @Test static func aReplacedThemeComesBackFromItsEarlierVersions() async throws {
        let folder = try TemporaryFolder.current.url.appending(component: "Themes")
        let store = ThemeStore(directory: folder, versionLimit: 2)
        let first = try await store.save(ThemeDocument(name: "First"))
        let last = try await ["Second", "Third", "Last"].async.reduce(first) { previous, name in try await store.save(ThemeDocument(name: name, id: first.document.id), replacing: previous) }
        let versions = await store.versions(of: last)
        expectNoDifference(Set(versions.map(\.document.name)), ["Second", "Third"])
        let restored = try await store.save(#require(versions.last).document, replacing: last)
        let kept = try await store.read().entries[first.document.id]
        expectNoDifference(kept, restored)
    }

    @Test func aThemeThatCannotBeSavedLeavesItsFileAndVersionsAlone() async throws {
        let saved = try await store.save(studio)
        let contents = try Data(contentsOf: saved.file)
        let parent = UUID()
        let refused = await #expect(throws: InterfaceError.self) { try await store.save(ThemeDocument(name: "Child", id: studio.id, parent: parent), replacing: saved) }
        expectNoDifference(refused?[case: \.missingParent]?.parent, parent)
        expectNoDifference(try Data(contentsOf: saved.file), contents)
        let versions = await store.versions(of: saved)
        expectNoDifference(versions.map(\.document.name), [])
    }

    @Test func aReplacedFileKeepsItsFinderTags() async throws {
        let saved = try await store.save(studio)
        try (saved.file as NSURL).setResourceValue(["Blue"], forKey: .tagNamesKey)
        let renamed = try await store.save(ThemeDocument(name: "Renamed", id: studio.id), replacing: saved)
        let tags = try URL(filePath: renamed.file.path(percentEncoded: false)).resourceValues(forKeys: [.tagNamesKey]).tagNames
        expectNoDifference(tags, ["Blue"])
    }

    @Test(arguments: [0, 1]) func aThemeFileLoadsUpToTheSizeLimit(excess: Int) async throws {
        try folder.createDirectory()
        let file = folder.appending(component: "full.json")
        let theme = ThemeDocument(name: "Full")
        let contents = try theme.encoded()
        let padding = Data(repeating: UInt8(ascii: " "), count: ThemeDocument.maximumDocumentBytes + excess - contents.count)
        try (contents + padding).write(to: file)
        let catalog = try await store.read()
        expectNoDifference(Array(catalog.entries.keys), excess == 0 ? [theme.id] : [])
        expectNoDifference(catalog.issues.map(\.file), excess == 0 ? [] : [file])
    }

    @Test func aFileThatIsNoThemeIsAnIssueBesideTheOthersUntilItIsTrashed() async throws {
        try await store.save(studio)
        try Data("{invalid json".utf8).write(to: folder.appending(component: "broken.json"))
        let catalog = try await store.read()
        expectNoDifference(Array(catalog.entries.keys), [studio.id])
        expectNoDifference(catalog.issues.map(\.file.lastPathComponent), ["broken.json"])
        try await store.trash(#require(catalog.issues.first).file)
        let cleaned = try await store.read()
        expectNoDifference(cleaned.issues.map(\.file), [])
    }

    @Test func themesCreatedAtOnceAreAllKept() async throws {
        let documents = (0..<6).map { ThemeDocument(name: "Batch \($0)") }
        try await documents.concurrentForEach(maxConcurrent: documents.count) { [store] document in try await store.save(document) }
        let catalog = try await store.read()
        expectNoDifference(Set(catalog.entries.keys), Set(documents.map(\.id)))
    }

    @Test(.timeLimit(.minutes(1))) func aReaderSeesTheCatalogAfterEachWrite() async throws {
        try await store.save(ThemeDocument(name: "Initial"))
        var updates = try await store.updates().map { $0.entries.values.map(\.document.name).sorted() }.makeAsyncIterator()
        var names = [try await updates.next()]
        let second = try await store.save(ThemeDocument(name: "Second"))
        names.append(try await updates.next())
        let renamed = try await store.save(ThemeDocument(name: "Renamed", id: second.document.id), replacing: second)
        names.append(try await updates.next())
        try await store.trash(renamed.file)
        names.append(try await updates.next())
        expectNoDifference(names, [["Initial"], ["Initial", "Second"], ["Initial", "Renamed"], ["Initial"]])
    }
}
