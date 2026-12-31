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

    var body: some View {
        VStack {
            ForEach(0..<previews.count, id: \.self) { _ in
                Color.clear.themeDocument(session).onAppear { previews.mounted += 1 }.onDisappear { previews.mounted -= 1 }
            }
        }
    }
}

private func id(_ number: UInt8) -> UUID { UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, number)) }

// --- [TESTS] ---------------------------------------------------------------------------

struct ThemeDocumentTests {

    // --- [DOCUMENTS]

    @Test func aThemeTakesWhatItLeavesOutFromItsNearestParent() throws {
        let root = ThemeDocument(name: "Root", id: id(1), metrics: MetricsOverride(density: .compact, itemSpacing: 6, contentPadding: 9, radii: [.card: 4, .panel: 8]))
        let branch = ThemeDocument(name: "Branch", id: id(2), parent: root.id, metrics: MetricsOverride(contentPadding: 14, radii: [.panel: 0]))
        let leaf = ThemeDocument(name: "Leaf", id: id(3), parent: branch.id, colors: [.dark: [.surface: surface]])
        let themes = [root.id: root, branch.id: branch]
        let theme = try leaf.resolve { themes[$0] }.applying(to: .default)
        expectNoDifference([theme.spacing.item, theme.spacing.contentPadding, theme.spacing.section], [6, 14, SpacingScale.compact.section])
        expectNoDifference(theme.radii, CornerRadii(control: 5, card: 4, panel: 0, sheet: 14))
    }

    @Test func aStoredThemeReadsBackWhole() throws {
        let document = ThemeDocument(
            name: "Paper", id: id(1), parent: id(2), variant: .tonal,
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

    @Test(arguments: [1, 3] as [UInt8]) func aThemeThatDescendsFromItselfIsRefused(length: UInt8) {
        let ring = Dictionary(uniqueKeysWithValues: (0..<length).map { number in (id(number), ThemeDocument(name: "Theme", id: id(number), parent: id((number + 1) % length))) })
        let error = #expect(throws: InterfaceError.self) { try #require(ring[id(0)]).resolve { ring[$0] } }
        expectNoDifference(error?[case: \.inheritanceCycle].map { cycle in [cycle.document, cycle.ancestor] }, [id(length - 1), id(0)])
    }

    @Test func aMissingParentIsNamed() {
        let error = #expect(throws: InterfaceError.self) { try ThemeDocument(name: "Child", id: id(1), parent: id(2)).resolve { _ in nil } }
        expectNoDifference(error?[case: \.missingParent].map { missing in [missing.document, missing.parent] }, [id(1), id(2)])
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
        let theme = ThemeDocument(name: "Calm", id: id(1))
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
        let saved = try await store.save(ThemeDocument(name: "Studio", id: id(1)))
        try await store.save(ThemeDocument(name: "First", id: id(1)), replacing: saved)
        let stale = await #expect(throws: InterfaceError.self) { try await store.save(ThemeDocument(name: "Second", id: id(1)), replacing: saved) }
        expectNoDifference(stale?[case: \.staleDocument], id(1))
        let kept = try #require(try await store.read().entries[id(1)])
        expectNoDifference(kept.document.name, "First")
        let mismatched = await #expect(throws: InterfaceError.self) { try await store.save(ThemeDocument(name: "Other", id: id(2)), replacing: kept) }
        expectNoDifference(mismatched?[case: \.mismatchedReplacement].map { pair in [pair.original, pair.replacement] }, [id(1), id(2)])
    }

    @Test func aThemeFollowsAChangeOfItsParentAlone() async throws {
        let parent = try await store.save(ThemeDocument(name: "Parent", id: id(1), metrics: MetricsOverride(itemSpacing: 4)))
        try await store.save(ThemeDocument(name: "Child", id: id(2), parent: id(1)))
        try await store.save(ThemeDocument(name: "Parent", id: id(1), metrics: MetricsOverride(itemSpacing: 9)), replacing: parent)
        let themes = try await store.read().themes
        expectNoDifference(themes[id(2)]?.document.metrics?.itemSpacing, 9)
    }

    @Test func twoFilesOfOneThemeAreAnIssueOnBoth() async throws {
        let saved = try await store.save(ThemeDocument(name: "Studio", id: id(1)))
        try FileManager.default.copyItem(at: saved.file, to: folder.appending(component: "copy.json"))
        let catalog = try await store.read()
        expectNoDifference(Set(catalog.issues.map(\.file.lastPathComponent)), [saved.file.lastPathComponent, "copy.json"])
        expectNoDifference(catalog.issues.map { $0.error[case: \.duplicateDocument] }, [id(1), id(1)])
        let refused = await #expect(throws: InterfaceError.self) { try await store.save(ThemeDocument(name: "Third", id: id(1))) }
        expectNoDifference(refused?[case: \.duplicateDocument], id(1))
    }

    @Test static func aReplacedThemeComesBackFromItsEarlierVersions() async throws {
        let folder = try TemporaryFolder.current.url.appending(component: "Themes")
        let store = ThemeStore(directory: folder, versionLimit: 2)
        let first = try await store.save(ThemeDocument(name: "First", id: id(1)))
        let second = try await store.save(ThemeDocument(name: "Second", id: id(1)), replacing: first)
        let third = try await store.save(ThemeDocument(name: "Third", id: id(1)), replacing: second)
        let last = try await store.save(ThemeDocument(name: "Last", id: id(1)), replacing: third)
        let versions = await store.versions(of: last)
        expectNoDifference(Set(versions.map(\.document.name)), ["Second", "Third"])
        let restored = try await store.save(#require(versions.last).document, replacing: last)
        let kept = try await store.read().entries[id(1)]
        expectNoDifference(kept, restored)
    }

    @Test func aThemeThatCannotBeSavedLeavesItsFileAndVersionsAlone() async throws {
        let saved = try await store.save(ThemeDocument(name: "Studio", id: id(1)))
        let contents = try Data(contentsOf: saved.file)
        let refused = await #expect(throws: InterfaceError.self) { try await store.save(ThemeDocument(name: "Child", id: id(1), parent: id(2)), replacing: saved) }
        expectNoDifference(refused?[case: \.missingParent]?.parent, id(2))
        expectNoDifference(try Data(contentsOf: saved.file), contents)
        let versions = await store.versions(of: saved)
        expectNoDifference(versions.map(\.document.name), [])
    }

    @Test func aReplacedFileKeepsItsFinderTags() async throws {
        let saved = try await store.save(ThemeDocument(name: "Studio", id: id(1)))
        try (saved.file as NSURL).setResourceValue(["Blue"], forKey: .tagNamesKey)
        let renamed = try await store.save(ThemeDocument(name: "Renamed", id: id(1)), replacing: saved)
        let tags = try URL(filePath: renamed.file.path(percentEncoded: false)).resourceValues(forKeys: [.tagNamesKey]).tagNames
        expectNoDifference(tags, ["Blue"])
    }

    @Test(arguments: [(0, [2], []), (1, [], ["full.json"])] as [(Int, [UInt8], [String])]) func aThemeFileLoadsUpToTheSizeLimit(excess: Int, loaded: [UInt8], refused: [String]) async throws {
        try folder.createDirectory()
        let theme = try ThemeDocument(name: "Full", id: id(2)).encoded()
        let padding = Data(repeating: UInt8(ascii: " "), count: ThemeDocument.maximumDocumentBytes + excess - theme.count)
        try (theme + padding).write(to: folder.appending(component: "full.json"))
        let catalog = try await store.read()
        expectNoDifference(Array(catalog.entries.keys), loaded.map(id))
        expectNoDifference(catalog.issues.map(\.file.lastPathComponent), refused)
    }

    @Test func aFileThatIsNoThemeIsAnIssueBesideTheOthersUntilItIsTrashed() async throws {
        try await store.save(ThemeDocument(name: "Studio", id: id(1)))
        try Data("{invalid json".utf8).write(to: folder.appending(component: "broken.json"))
        let catalog = try await store.read()
        expectNoDifference(Array(catalog.entries.keys), [id(1)])
        expectNoDifference(catalog.issues.map(\.file.lastPathComponent), ["broken.json"])
        try await store.trash(#require(catalog.issues.first).file)
        let cleaned = try await store.read()
        expectNoDifference(cleaned.issues.map(\.file), [])
    }

    @Test func themesCreatedAtOnceAreAllKept() async throws {
        let numbers = UInt8.zero..<6
        _ = try await numbers.concurrentMap(maxConcurrent: numbers.count) { [store] number in try await store.save(ThemeDocument(name: "Batch \(number)", id: id(number))) }
        let catalog = try await store.read()
        expectNoDifference(Set(catalog.entries.keys), Set(numbers.map(id)))
    }

    @Test(.timeLimit(.minutes(1))) func aReaderSeesTheCatalogAfterEachWrite() async throws {
        try await store.save(ThemeDocument(name: "Initial", id: id(1)))
        var updates = try await store.updates().map { $0.entries.values.map(\.document.name).sorted() }.makeAsyncIterator()
        var names = [try await updates.next()]
        let second = try await store.save(ThemeDocument(name: "Second", id: id(2)))
        names.append(try await updates.next())
        let renamed = try await store.save(ThemeDocument(name: "Renamed", id: id(2)), replacing: second)
        names.append(try await updates.next())
        try await store.trash(renamed.file)
        names.append(try await updates.next())
        expectNoDifference(names, [["Initial"], ["Initial", "Second"], ["Initial", "Renamed"], ["Initial"]])
    }
}
