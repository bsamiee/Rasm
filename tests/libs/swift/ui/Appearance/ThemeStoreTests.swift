@testable internal import Appearance
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Color
internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ThemeStoreTests {
    @Test
    func documentRoundTripsDagDiamondSelfAndMultiHopCyclesAndUnknownKeys() throws {
        let rootID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 10))
        let leftID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 11))
        let rightID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 12))
        let leafID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 13))
        let customAccent = PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.2, 0.55, 0.95))
        let darkSurface = PerceptualColor(gamut: .displayP3, encoded: SIMD3(0.1, 0.12, 0.15))
        let root = ThemeDocument(
            name: "Base",
            id: rootID,
            colors: [.all: [.accent: customAccent]],
            metrics: MetricsOverride(density: .compact, itemSpacing: 6),
        )
        let left = ThemeDocument(
            name: "LeftBranch",
            id: leftID,
            parent: rootID,
            metrics: MetricsOverride(contentPadding: 14),
        )
        let right = ThemeDocument(
            name: "RightBranch",
            id: rightID,
            parent: rootID,
            metrics: MetricsOverride(cornerRadius: 12),
        )
        let leaf = ThemeDocument(
            name: "Leaf",
            id: leafID,
            parent: leftID,
            colors: [.dark: [.surface: darkSurface]],
        )
        let dagMap = [rootID: root, leftID: left, rightID: right, leafID: leaf]
        var memo: [UUID: Result<ThemeDocument.Resolved, ThemeError>] = [:]
        let leafResolved = try leaf.resolve(lookingUp: { id in dagMap[id] }, memo: &memo).get()
        let rightResolved = try right.resolve(lookingUp: { id in dagMap[id] }, memo: &memo).get()
        let leafTheme = leafResolved.applying(to: .default)
        let rightTheme = rightResolved.applying(to: .default)
        let decoded = try JSONDecoder().decode(ThemeDocument.self, from: leaf.encoded())

        let selfCycle = ThemeDocument(name: "SelfLoop", id: rootID, parent: rootID)
        let cycleA = ThemeDocument(name: "LoopA", id: rootID, parent: leftID)
        let cycleB = ThemeDocument(name: "LoopB", id: leftID, parent: rightID)
        let cycleC = ThemeDocument(name: "LoopC", id: rightID, parent: rootID)
        let cycleMap = [rootID: cycleA, leftID: cycleB, rightID: cycleC]

        let nonFiniteDoc = ThemeDocument(
            name: "Sanitized",
            id: leafID,
            colors: [.light: [.accent: PerceptualColor(xyz: SIMD3(.nan, .infinity, 0.2), alpha: .nan)]],
            metrics: MetricsOverride(itemSpacing: .nan),
        )
        let sanitizedBytes = try nonFiniteDoc.encoded()
        let sanitizedJSON = String(decoding: sanitizedBytes, as: UTF8.self)
        let sanitizedDecoded = try JSONDecoder().decode(ThemeDocument.self, from: sanitizedBytes)

        let unknownKeyJSON = Data(#"{"schemaVersion":1,"id":"00000000-0000-0000-0000-000000000010","name":"Bad","colors":{},"unexpected":true}"#.utf8)
        let unsupportedVersionJSON = Data(#"{"schemaVersion":99,"id":"00000000-0000-0000-0000-000000000010","name":"Future"}"#.utf8)
        let blankNameJSON = Data(#"{"schemaVersion":1,"id":"00000000-0000-0000-0000-000000000010","name":"   "}"#.utf8)

        let inheritedSpacingMatches = leafTheme.spacing.item == 6 && leafTheme.spacing.contentPadding == 14
        let rightInheritedIndependently = rightTheme.spacing.item == 6 && rightTheme.radii.panel == 12 && rightTheme.spacing.contentPadding == SpacingScale.compact.contentPadding
        let memoPopulatedForAll = memo.count == 4
        let sanitizedClean = !sanitizedJSON.contains("nan") && !sanitizedJSON.contains("inf") && sanitizedDecoded.name == "Sanitized"

        let metadataMatches = decoded.id == leaf.id && decoded.name == leaf.name && decoded.parent == leaf.parent
        let decodedSurface = decoded.colors[.dark]?[.surface]
        let surfaceRoundTripped =
            decodedSurface.map { color in
                abs(color.xyz.x - darkSurface.xyz.x) < 1e-6
                    && abs(color.xyz.y - darkSurface.xyz.y) < 1e-6
                    && abs(color.xyz.z - darkSurface.xyz.z) < 1e-6
            } ?? false

        #expect(metadataMatches)
        #expect(surfaceRoundTripped)
        #expect(inheritedSpacingMatches)
        #expect(rightInheritedIndependently)
        #expect(memoPopulatedForAll)
        #expect(sanitizedClean)
        #expect(throws: ThemeError(document: rootID, reason: .inheritanceCycle(document: rootID, ancestor: rootID))) {
            try selfCycle.resolve { id in id == rootID ? selfCycle : nil }
        }
        #expect(throws: ThemeError(document: rightID, reason: .inheritanceCycle(document: rightID, ancestor: rootID))) {
            try cycleA.resolve { id in cycleMap[id] }
        }
        #expect(throws: ThemeError(document: leftID, reason: .missingParent(document: leftID, parent: rootID))) {
            try left.resolve { _ in nil }
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ThemeDocument.self, from: unknownKeyJSON)
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ThemeDocument.self, from: unsupportedVersionJSON)
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ThemeDocument.self, from: blankNameJSON)
        }
    }

    @Test
    func importingTheSameThemeTwicePreservesBothCopies() async throws {
        try await withTemporaryDirectory { folder in
            let source = folder.appending(component: "Calm.json")
            let themeID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 20))
            let theme = ThemeDocument(name: "Calm", id: themeID)
            try theme.encoded().write(to: source)
            let store = ThemeStore(directory: folder.appending(component: "Library"))
            let first = try await store.importDocument(from: source)
            let original = try Data(contentsOf: first)
            let second = try await store.importDocument(from: source)
            let catalog = try await store.read()
            let distinctFiles = first != second
            let intactOriginal = try Data(contentsOf: first) == original
            let originalInstalled = catalog.entries[theme.id]?.document == theme
            let bothInstalled = catalog.entries.count == 2

            #expect(distinctFiles)
            #expect(intactOriginal)
            #expect(originalInstalled)
            #expect(bothInstalled)
        }
    }

    @Test
    func storeCrudConcurrentWritesStaleOverwriteAndCorruptAndOversizedTrashing() async throws {
        try await withTemporaryDirectory { folder in
            let library = folder.appending(component: "Themes")
            let store = ThemeStore(directory: library) { file in try FileManager.default.removeItem(at: file) }
            let docID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 30))
            let otherID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 31))
            let original = ThemeDocument(name: "Studio", id: docID)
            _ = try await store.create(original)
            let createdCatalog = try await store.read()
            let saved = try #require(createdCatalog.entries[docID])
            let updated = ThemeDocument(name: "Studio Revised", id: docID, metrics: MetricsOverride(density: .comfortable))

            try await store.update(updated, replacing: saved)
            let afterUpdate = try await store.read()
            let updatedSaved = try #require(afterUpdate.entries[docID])
            let applied = try #require(afterUpdate.themes[docID]).applying(to: .default)
            let updatePersisted = updatedSaved.document == updated && applied.spacing == SpacingScale.comfortable

            #expect(updatePersisted)

            let staleOverwriteError = await #expect(throws: ThemeError.self) {
                try await store.update(ThemeDocument(name: "Stale", id: docID), replacing: saved)
            }
            let isStaleReason = staleOverwriteError?.reason.is(\.staleDocument) == true
            #expect(isStaleReason)

            let mismatchError = await #expect(throws: ThemeError.self) {
                try await store.update(ThemeDocument(name: "Wrong", id: otherID), replacing: updatedSaved)
            }
            let isMismatchReason = mismatchError?.reason.is(\.mismatchedReplacement) == true
            #expect(isMismatchReason)

            let batchIDs: [UUID] = (50..<56).map { byte in UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(byte))) }
            let concurrentResults = await withTaskGroup(of: Result<Int, ThemeError>.self) { group in
                for (index, batchID) in batchIDs.enumerated() {
                    group.addTask {
                        await Result { () async throws(ThemeError) in
                            _ = try await store.create(ThemeDocument(name: "Batch \(index)", id: batchID))
                            _ = try await store.read()
                            return index
                        }
                    }
                }
                return await Array(group)
            }
            let allConcurrentSucceeded =
                concurrentResults.count == batchIDs.count
                && concurrentResults.allSatisfy { outcome in outcome.is(\.success) }
            #expect(allConcurrentSucceeded)

            let corruptFile = library.appending(component: "broken.json")
            try Data("{invalid json".utf8).write(to: corruptFile)
            let oversizedFile = library.appending(component: "huge.json")
            try Data(repeating: UInt8(ascii: " "), count: ThemeDocument.maximumDocumentBytes + 128).write(to: oversizedFile)

            let catalogWithIssues = try await store.read()
            let decodingIssue = try #require(catalogWithIssues.issues.first { issue in issue.error.reason.is(\.decoding) })
            let oversizedIssue = try #require(catalogWithIssues.issues.first { issue in issue.error.reason.is(\.oversizedFile) })
            let validThemesRetained = catalogWithIssues.entries.count == batchIDs.count + 1

            #expect(validThemesRetained)

            try await store.trash(decodingIssue)
            try await store.trash(oversizedIssue)
            let cleanedCatalog = try await store.read()
            let issuesCleared = cleanedCatalog.issues.isEmpty
            #expect(issuesCleared)

            try await store.trash(updatedSaved)
            let afterDelete = try await store.read()
            let deletedEntryGone = afterDelete.entries[docID] == nil
            #expect(deletedEntryGone)
        }
    }

    @Test
    func updatesStreamYieldsInitialAndSubsequentMutationsDeterministically() async throws {
        try await withTemporaryDirectory { folder in
            let store = ThemeStore(directory: folder.appending(component: "StreamThemes")) { file in try FileManager.default.removeItem(at: file) }
            let docID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 40))
            let secondID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 41))
            _ = try await store.create(ThemeDocument(name: "Initial", id: docID))
            let stream = try await store.updates()
            var iterator = stream.makeAsyncIterator()
            let initial = try #require(await iterator.next()).get()
            expectNoDifference(initial.entries[docID]?.document.name, "Initial")

            _ = try await store.create(ThemeDocument(name: "Second", id: secondID))
            let afterCreate = try #require(await iterator.next()).get()
            let savedSecond = try #require(afterCreate.entries[secondID])
            expectNoDifference(savedSecond.document.name, "Second")

            try await store.update(ThemeDocument(name: "Second Updated", id: secondID), replacing: savedSecond)
            let afterUpdate = try #require(await iterator.next()).get()
            let latestSecond = try #require(afterUpdate.entries[secondID])
            expectNoDifference(latestSecond.document.name, "Second Updated")

            try await store.trash(latestSecond)
            let afterTrash = try #require(await iterator.next()).get()
            let secondRemoved = afterTrash.entries[secondID] == nil
            #expect(secondRemoved)
            expectNoDifference(afterTrash.entries.count, 1)
        }
    }
}
