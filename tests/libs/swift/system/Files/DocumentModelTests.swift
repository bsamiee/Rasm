internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Files
internal import Foundation
internal import Observation
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Settings: Codable, Equatable, Sendable {
    var count = 0
    var name = "first"
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct DocumentModelTests {
    private let folder: URL
    private var url: URL { folder.appending(component: "settings.json") }

    init() throws { folder = try TemporaryFolder.current.url }

    private func store(_ options: DocumentModel<Settings>.Options = .init()) -> DocumentModel<Settings> { DocumentModel(.file(url), initial: Settings(), options: options) }

    private func text(at file: URL? = nil) throws -> String { try String(contentsOf: file ?? url, encoding: .utf8) }

    private func running(_ store: DocumentModel<Settings>, on clock: HeldClock, _ body: () async throws -> Void) async throws {
        let run = Task { await store.run(clock: clock) { error in Issue.record(error) } }
        defer {
            run.cancel()
            await run.value
        }
        try await body()
    }

    // --- [SAVING]

    @Test func anAbsentFileIsWrittenByTheFirstEditAlone() async throws {
        let store = store()
        let untouched = try await store.save()
        #expect(!untouched)
        #expect(try url.status() == nil)
        store.count = 3
        let written = try await store.save()
        let repeated = try await store.save()
        expectNoDifference([written, repeated], [true, false])
        expectNoDifference(try text(), #"{"count":3,"name":"first"}"# + "\n")
        expectNoDifference(self.store().value, Settings(count: 3))
    }

    @Test func defaultsUseTheRequestedDomainAndNativePropertyListValues() async throws {
        let suite = UUID().uuidString
        let domain = try #require(UserDefaults(suiteName: suite))
        defer { domain.removePersistentDomain(forName: suite) }
        let target = DocumentLocation.defaults("selection", in: domain)
        let first = DocumentModel(target, initial: Settings())
        first.count = 3
        try await first.save()
        expectNoDifference(domain.dictionary(forKey: "selection")?["count"] as? Int, 3)
        expectNoDifference(DocumentModel(target, initial: Settings()).value, Settings(count: 3))
        #expect(first.url == nil)
        try await first.restore()
        expectNoDifference(DocumentModel(target, initial: Settings()).value, Settings())
    }

    @Test func propertyListDocumentsCanMergeConcurrentChanges() async throws {
        let model = store(.init(format: .propertyList(), conflict: .merge { _, local, external in Settings(count: local.count, name: external.name) }))
        model.count = 7
        let file = CodableFile<Settings>(url, format: .propertyList())
        try file.write(Settings(name: "external"))
        try await model.save()
        expectNoDifference(try file.read(), Settings(count: 7, name: "external"))
    }

    @Test func coordinatingTwoItemsUsesBothGrantedLocations() async throws {
        let destination = folder.appending(component: "output")
        try Data("a".utf8).write(to: url)
        let intents: [NSFileAccessIntent] = [.readingIntent(with: url, options: .withoutChanges), .writingIntent(with: destination, options: .forReplacing)]
        try await NSFileCoordinator(filePresenter: nil).coordinate(intents) { granted throws(FileError) in
            try FileError.catching(at: granted[0].url.localPath) { try FileManager.default.copyItem(at: granted[0].url, to: granted[1].url) }
        }
        expectNoDifference(try Data(contentsOf: destination), Data("a".utf8))
    }

    @Test func localEditsKeepFieldsWrittenByAnotherVersion() async throws {
        try Data(#"{"count": 1, "later": {"kept": [1, null]}, "name": "second"}"#.utf8).write(to: url)
        let store = store()
        store.count += 1
        try await store.save()
        expectNoDifference(try text(), #"{"count":2,"later":{"kept":[1,null]},"name":"second"}"# + "\n")
    }

    @Test func importingAndUndoingAnOpaqueChangeReplaceTheWholeDocument() async throws {
        let copy = folder.appending(component: "copy.json")
        let old = #"{"count":1,"extra":false,"name":"first"}"#
        let new = #"{"count":1,"extra":true,"name":"first"}"#
        try Data(old.utf8).write(to: url)
        try Data(new.utf8).write(to: copy)
        let store = store(.init(isUndoRegistrationEnabled: true, format: .json(encoder: JSONEncoder(outputFormatting: [.sortedKeys]))))
        try await store.restore(from: copy)
        expectNoDifference(try text(), new)
        store.undoManager.undo()
        try await store.save()
        expectNoDifference(try text(), old)
    }

    @Test func anExternalChangeToUnknownFieldsSurvivesALocalEdit() async throws {
        try Data(#"{"count":1,"extra":false,"name":"first"}"#.utf8).write(to: url)
        let store = store()
        store.count = 2
        try Data(#"{"count":1,"extra":true,"name":"first"}"#.utf8).write(to: url, options: .atomic)
        try await store.save()
        expectNoDifference(try text(), #"{"count":2,"extra":true,"name":"first"}"# + "\n")
    }

    @Test func arrayAndScalarRootsUseTheSuppliedCodec() async throws {
        let instant = Date(timeIntervalSince1970: 123)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let options = DocumentModel<Date>.Options(format: .json(encoder: encoder, decoder: decoder, endsWithNewline: true))
        let date = DocumentModel(.file(url), initial: Date.distantPast, options: options)
        date.value = instant
        try await date.save()
        expectNoDifference(try text(), "123\n")
        expectNoDifference(DocumentModel(.file(url), initial: Date.distantPast, options: options).value, instant)
        let list = folder.appending(component: "list.json")
        let array = DocumentModel(.file(list), initial: [Int]())
        array.value = [1, 2]
        try await array.save()
        expectNoDifference(DocumentModel(.file(list), initial: [Int]()).value, [1, 2])
    }

    @Test(arguments: [false, true]) func anUnreadableFileIsReplacedOnlyWhereItsStoreMayReplaceIt(isReplaceable: Bool) async throws {
        try Data("{".utf8).write(to: url)
        let store = store(.init(replacesInvalidContents: isReplaceable))
        expectNoDifference(store.value, Settings())
        #expect(store.failure?.is(\.decoding) == true)
        store.count = 1
        let saved = await Result { () async throws(FileError) in try await store.save() }
        expectNoDifference(saved[case: \.failure]?.is(\.decoding), isReplaceable ? nil : true)
        #expect(store.failure?.is(\.decoding) == (isReplaceable ? nil : true))
        expectNoDifference(try text(), isReplaceable ? #"{"count":1,"name":"first"}"# + "\n" : "{")
    }

    @Test func aPublisherCanRepairDamagedContentsWithItsInitialValue() async throws {
        try Data("[".utf8).write(to: url)
        let store = store(.init(replacesInvalidContents: true))
        let written = try await store.save({ _ in Settings() })
        #expect(written)
        expectNoDifference(try CodableFile<Settings>(url).read(), Settings())
        #expect(store.failure == nil)
    }

    @Test func recoveryNeverOverwritesARepairMadeSinceTheRead() async throws {
        try Data("{".utf8).write(to: url)
        let store = store(.init(replacesInvalidContents: true))
        store.count = 1
        try CodableFile<Settings>(url).write(Settings(count: 7))
        let refusal = await #expect(throws: FileError.self) { try await store.save() }
        expectNoDifference(refusal?[case: \.changedExternally], try url.localPath)
        expectNoDifference([store.count, self.store().count], [7, 7])
    }

    @Test func aReadLimitCannotAuthorizeReplacement() async throws {
        try CodableFile<Settings>(url).write(Settings(count: 7))
        let store = store(.init(replacesInvalidContents: true, maximumBytes: 1))
        store.count = 1
        let refusal = await #expect(throws: FileError.self) { try await store.save() }
        expectNoDifference(refusal?[case: \.system]?.0, .fileTooLarge)
        expectNoDifference(self.store().count, 7)
    }

    @Test func anEditLargerThanTheReadLimitLeavesTheLastReadableVersion() async throws {
        let original = #"{"count":1,"name":"first"}"#
        try Data(original.utf8).write(to: url)
        let store = store(.init(format: .json(encoder: JSONEncoder(outputFormatting: [.sortedKeys])), maximumBytes: original.utf8.count))
        store.name = "a longer name"
        let refusal = await #expect(throws: FileError.self) { try await store.save() }
        expectNoDifference(refusal?[case: \.system]?.0, .fileTooLarge)
        expectNoDifference(try text(), original)
        expectNoDifference(store.name, "a longer name")
    }

    @Test func onlyASuccessfulUpdatePublishes() async throws {
        let store = store()
        var published: [Int] = []
        let skipped = try await store.save({ _ in nil }, publishing: { published.append($0.count) })
        #expect(!skipped)
        #expect(try url.status() == nil)
        try await store.save(
            { current in Settings(count: current.count + 1) },
            publishing: { previous in
                published.append(previous.count)
                expectNoDifference(self.store().count, 1)
                expectNoDifference(store.count, 1)
            })
        try Data("{".utf8).write(to: url, options: .atomic)
        let refusal = await #expect(throws: FileError.self) { try await store.save({ _ in Settings(count: 2) }, publishing: { published.append($0.count) }) }
        #expect(refusal?.is(\.decoding) == true)
        expectNoDifference(store.count, 1)
        expectNoDifference(published, [0])
    }

    @Test func aBurstOfEditsIsWrittenOnceAfterItsDelayAndTheLastOneAtTheEnd() async throws {
        let delay = Duration.seconds(2)
        let (file, store, elapsed) = (url, store(.init(autosavingDelay: delay)), Deferred<Void, Never>())
        try await running(store, on: .passing([delay], after: elapsed)) {
            (1...3).forEach { count in store.count = count }
            #expect(try url.status() == nil)
            async let saved: Void = TemporaryFolder.waitForFile(at: file)
            elapsed.resolve()
            try await saved
            expectNoDifference(try text(), #"{"count":3,"name":"first"}"# + "\n")
            store.name = "last"
        }
        expectNoDifference(self.store().value, Settings(count: 3, name: "last"))
    }

    // --- [EDITING]

    @Test func consecutiveEditsAreIndependentEvenInOneRunLoopTurn() {
        let store = store(.init(isUndoRegistrationEnabled: true))
        store.count = 1
        store.count = 2
        store.count = 2
        store.undoManager.undo()
        expectNoDifference(store.count, 1)
        store.undoManager.undo()
        expectNoDifference(store.count, 0)
        #expect(!store.undoManager.canUndo)
    }

    @Test func editsOfOneGestureAreOneStepOfUndo() {
        let store = store(.init(isUndoRegistrationEnabled: true))
        store.editing(true)
        store.editing(true)
        (1...3).forEach { count in store.count = count }
        store.editing(false)
        #expect(!store.undoManager.canUndo)
        store.editing(false)
        store.undoManager.undo()
        expectNoDifference(store.value, Settings())
        store.undoManager.redo()
        expectNoDifference(store.value, Settings(count: 3))
    }

    @Test func undoDuringAGestureEndsItAndRedoReturnsToWhereItBegan() {
        let store = store(.init(isUndoRegistrationEnabled: true))
        store.count = 1
        store.editing(true)
        store.count = 2
        store.undoManager.undo()
        expectNoDifference(store.value, Settings())
        store.undoManager.redo()
        expectNoDifference(store.value, Settings(count: 1))
    }

    @Test func aReaderOfOneFieldIsToldOfThatFieldAlone() {
        let changes = Mutex<[String]>([])
        let store = store()
        func observe<Member>(_ name: String, _ read: () -> Member) { _ = withObservationTracking(read) { changes.withLock { $0.append(name) } } }
        observe("name") { store.name }
        observe("value") { store.value }
        store.count = 0
        expectNoDifference(changes.withLock(\.self), [])
        store.count = 1
        expectNoDifference(changes.withLock(\.self), ["value"])
        store.value = Settings(count: 1, name: "second")
        expectNoDifference(changes.withLock(\.self), ["value", "name"])
    }

    // --- [EXTERNAL_CHANGES]

    @Test func aFileAnotherProgramChangedWinsAndTheEditComesBackByUndo() async throws {
        let store = store(.init(versionLimit: 3, isUndoRegistrationEnabled: true))
        store.count = 1
        try await store.save()
        try CodableFile<Settings>(url).write(Settings(count: 7, name: "other"))
        store.count = 2
        store.undoManager.removeAllActions()
        let refused = await #expect(throws: FileError.self) { try await store.save() }
        expectNoDifference(refused?[case: \.changedExternally], try url.localPath)
        expectNoDifference(store.value, Settings(count: 7, name: "other"))
        expectNoDifference(store.conflict?.local.count, 2)
        expectNoDifference(store.conflict?.external.count, 7)
        let kept = try #require(store.versions.first)
        let local = try await store.contents(of: kept.url)
        expectNoDifference(local, Settings(count: 2))
        store.undoManager.undo()
        try await store.save()
        expectNoDifference(self.store().value, Settings(count: 2))
    }

    @Test func aFileRemovedOrRewrittenAsItWasTakesTheNextEdit() async throws {
        let store = store()
        store.count = 1
        try await store.save()
        try url.remove()
        store.count = 2
        try await store.save()
        try CodableFile<Settings>(url).write(Settings(count: 2))
        store.count = 3
        try await store.save()
        expectNoDifference(self.store().value, Settings(count: 3))
    }

    @Test func aCoordinatedRenameRedirectsLaterEditsAndStopsObservingTheOldName() async throws {
        let store = store(.init(observesExternalChanges: true))
        let moved = folder.appending(component: "moved.json")
        try CodableFile<Settings>(url).write(Settings(count: 4))
        try await running(store, on: .stopped) {
            try #require(await Observations { store.count == 4 }.contains(true))
            let source = url
            let completed = Deferred<Void, FileError>()
            OperationQueue().addOperation {
                let coordinator = NSFileCoordinator()
                var refusal: NSError?
                var outcome: Result<Void, FileError>?
                unsafe coordinator.coordinate(writingItemAt: source, options: .forMoving, writingItemAt: moved, options: .forReplacing, error: &refusal) { original, destination in
                    outcome = Result { () throws(FileError) in
                        coordinator.item(at: original, willMoveTo: destination)
                        try FileError.catching(at: original.localPath) { try FileManager.default.moveItem(at: original, to: destination) }
                        coordinator.item(at: original, didMoveTo: destination)
                    }
                }
                completed.resolve(with: outcome ?? .failure(refusal.map { FileError($0) } ?? .cancelled))
            }
            try await completed.value()
            try #require(await Observations { store.url?.lastPathComponent == moved.lastPathComponent }.contains(true))
            try CodableFile<Settings>(url).write(Settings(count: 99))
            store.count = 5
        }
        expectNoDifference(try CodableFile<Settings>(moved).read()?.count, 5)
        expectNoDifference(self.store().count, 99)
    }

    @Test func aCancelledRequestDoesNotPublishAnEdit() async throws {
        let store = store()
        let request = Task { () -> Result<Bool, FileError> in await Result { () async throws(FileError) in try await store.save({ _ in Settings(count: 1) }) } }
        request.cancel()
        let result = await request.value
        #expect(result.failure?.isCancellation == true)
        expectNoDifference(store.value, Settings())
        #expect(try url.status() == nil)
    }

    @Test func aFollowedFileIsReadAgainAfterEachChangeAndMayBeUnreadableBetweenThem() async throws {
        let store = store(.init(observesExternalChanges: true))
        let (failures, failed) = AsyncStream<FileError>.makeStream()
        let run = Task { await store.run(clock: HeldClock.stopped) { error in failed.yield(error) } }
        defer {
            run.cancel()
            await run.value
        }
        try CodableFile<Settings>(url).write(Settings(count: 5))
        #expect(await Observations { store.count == 5 }.contains(true))
        try Data("{".utf8).write(to: url)
        let failure = try await failures.requireFirst()
        #expect(failure.is(\.decoding))
        expectNoDifference(store.value, Settings(count: 5))
        try CodableFile<Settings>(url).write(Settings(count: 6))
        #expect(await Observations { store.count == 6 }.contains(true))
        #expect(store.failure == nil)
    }

    // --- [DOCUMENTS]

    @Test func restoringWithoutASourceResetsTheKnownFieldsAndKeepsTheRest() async throws {
        try Data(#"{"count":8,"extra":true,"name":"previous"}"#.utf8).write(to: url)
        let store = store(.init(isUndoRegistrationEnabled: true))
        try await store.restore()
        expectNoDifference(try text(), #"{"count":0,"extra":true,"name":"first"}"# + "\n")
        store.undoManager.undo()
        expectNoDifference(store.value, Settings(count: 8, name: "previous"))
    }

    @Test func openingDoesNotCreateAnotherFileOrDropAnEditWhenSavingFails() async throws {
        let other = folder.appending(component: "other.json")
        try Data("{".utf8).write(to: url)
        let store = store()
        store.count = 1
        let refusal = await #expect(throws: FileError.self) { try await store.open(other, creating: .matching(nil)) }
        #expect(refusal?.is(\.decoding) == true)
        #expect(try other.status() == nil)
        expectNoDifference(store.count, 1)
    }

    @Test func theLastVersionsOfADocumentCanBeReadAndRestored() async throws {
        let store = store(.init(versionLimit: 2, isUndoRegistrationEnabled: true))
        try await (1...4).async.forEach { count in
            store.count = count
            try await store.save()
        }
        let all = try await FileVersion.read(.other, of: url) { $0.url }
        #expect(Set(store.versions.map(\.url)).isSubset(of: Set(all)))
        let versions = try await store.versions.concurrentMap { version async throws(FileError) in try await store.contents(of: version.url).count }
        expectNoDifference(versions, [3, 2])
        store.undoManager.removeAllActions()
        try await store.restore(from: #require(store.versions.last).url)
        expectNoDifference(self.store().value, Settings(count: 2))
        store.undoManager.undo()
        expectNoDifference(store.value, Settings(count: 4))
    }

    @Test func openingAnotherDocumentSavesTheOneItLeaves() async throws {
        let other = folder.appending(component: "other.json")
        let store = store(.init(isUndoRegistrationEnabled: true))
        store.count = 1
        let missing = await #expect(throws: FileError.self) { try await store.open(other) }
        expectNoDifference(missing?[case: \.system]?.0, .noSuchFileOrDirectory)
        expectNoDifference(store.url?.lastPathComponent, "settings.json")
        try await store.open(other, creating: .matching(nil))
        expectNoDifference(store.value, Settings())
        #expect(!store.undoManager.canUndo)
        expectNoDifference(try text(at: other), #"{"count":0,"name":"first"}"# + "\n")
        expectNoDifference(self.store().value, Settings(count: 1))
        store.count = 9
        try await store.open(url)
        expectNoDifference([store.count, DocumentModel(.file(other), initial: Settings()).count], [1, 9])
    }

    @Test func openingACatalogDistinguishesMissingFromNewAndCreationRequiresVacancy() async throws {
        let name = UUID().uuidString
        let domain = try #require(UserDefaults(suiteName: name))
        defer { domain.removePersistentDomain(forName: name) }
        let other = folder.appending(component: "work.json")
        let model = DocumentModel(.file(url), initial: Settings(), catalog: ("recent", domain))
        try await model.open(other, creating: .matching(nil))
        expectNoDifference(model.documents.map(\.name), ["work", "settings"])
        try await model.save { _ in Settings(count: 8) }
        await #expect(throws: FileError.self) { try await model.open(other, creating: .matching(nil)) }
        expectNoDifference(try CodableFile<Settings>(other).read()?.count, 8)
        try other.remove()
        let reopened = DocumentModel(.file(url), initial: Settings(), catalog: ("recent", domain))
        expectNoDifference(reopened.failure?[case: \.system]?.0, .noSuchFileOrDirectory)
        reopened.count = 4
        await #expect(throws: FileError.self) { try await reopened.save() }
        #expect(try other.status() == nil)
    }

    @Test func creatingTheOpenDocumentAgainStartsItOverAndUndoBringsItBack() async throws {
        let store = store(.init(isUndoRegistrationEnabled: true))
        store.count = 1
        try await store.save()
        store.undoManager.removeAllActions()
        try await store.open(url, creating: .any)
        expectNoDifference([store.value, self.store().value], [Settings(), Settings()])
        store.undoManager.undo()
        expectNoDifference(store.value, Settings(count: 1))
    }

    @Test func anExportHoldsTheUnsavedValueAndAnImportReplacesAnUnreadableFile() async throws {
        let copy = folder.appending(component: "copy.json")
        let source = store()
        source.name = "exported"
        try await source.save(to: copy)
        #expect(try url.status() == nil)
        try Data("[".utf8).write(to: url)
        let target = store()
        try await target.restore(from: copy)
        expectNoDifference(target.value, Settings(name: "exported"))
        #expect(target.failure == nil)
        expectNoDifference(try text(), try text(at: copy))
    }
}
