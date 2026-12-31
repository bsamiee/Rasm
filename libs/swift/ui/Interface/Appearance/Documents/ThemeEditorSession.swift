internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
public import Foundation
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable public final class ThemeEditorSession {
    public enum Source: Sendable {
        case document(ThemeDocument)
        case saved(ThemeStore.Entry)

        var document: ThemeDocument {
            switch self {
            case .document(let document): document
            case .saved(let entry): entry.document
            }
        }
    }

    private struct Reading: Sendable {
        let document: ThemeDocument
        let resolution: Result<ThemeDocument.Resolved, InterfaceError>
        let parent: ThemeDocument.Resolved?
        let parents: [ThemeDocument]
    }

    private static let previews = SharedTasks<ObjectIdentifier, Void, Never>()

    public private(set) var draft: ThemeDocument

    private(set) var parentThemes: [ThemeDocument] = []
    private(set) var parent: ThemeDocument.Resolved?
    private let store: ThemeStore
    private var source: Source
    private var saving: ThemeDocument?
    private var savedDraft: ThemeDocument?
    public private(set) var preview: ThemeDocument.Resolved?
    private var invalid: (draft: ThemeDocument, error: InterfaceError)?
    private var observationFailure: InterfaceError?
    private var failedSave: (draft: ThemeDocument, error: InterfaceError)?

    @ObservationIgnored private var activation = UUID()

    public init(_ source: Source, in store: ThemeStore) {
        self.source = source
        self.store = store
        draft = source.document
    }

    public var validationError: InterfaceError? { observationFailure ?? invalid.flatMap { $0.draft == draft ? $0.error : nil } }
    public var hasChanges: Bool { draft != source.document }
    public var isSaving: Bool { saving != nil }
    public var saveError: InterfaceError? { failedSave.flatMap { $0.draft == draft ? $0.error : nil } }

    var checkedPreview: ThemeDocument.Resolved? { preview.flatMap { $0.source == draft && validationError == nil ? $0 : nil } }

    // --- [EDITING]

    public func edit(_ name: String? = nil, undoManager: UndoManager? = nil, _ change: (inout ThemeDocument) -> Void) {
        var next = draft
        change(&next)
        switch next.id {
        case draft.id where next != draft: restore(next, action: name, undoManager: undoManager)
        default: ()
        }
    }

    public func discardChanges(undoManager: UndoManager? = nil) {
        undoManager?.removeAllActions(withTarget: self)
        (draft, failedSave) = (source.document, nil)
    }

    @discardableResult public func save() async throws(InterfaceError) -> ThemeStore.Entry {
        let submitted =
            switch saving {
            case let pending?: throw InterfaceError.saveInProgress(pending.id)
            case nil: draft
            }
        (saving, failedSave) = (submitted, nil)
        defer { saving = nil }
        let original: ThemeStore.Entry? =
            switch source {
            case .document: nil
            case .saved(let entry): entry
            }
        do throws(InterfaceError) {
            let entry = try await store.save(submitted, replacing: original)
            (savedDraft, draft) = draft == submitted ? (nil, entry.document) : (submitted, draft)
            source = .saved(entry)
            return entry
        } catch {
            failedSave = draft == submitted ? (submitted, error) : nil
            throw error
        }
    }

    private func restore(_ document: ThemeDocument, action: String?, undoManager: UndoManager?) {
        let inverse = draft
        undoManager?.registerUndo(withTarget: self) { [weak undoManager] session in
            let restored = session.savedDraft == inverse ? session.source.document : inverse
            session.restore(restored, action: action, undoManager: undoManager)
        }
        switch action {
        case let action?: undoManager?.setActionName(action)
        case nil: ()
        }
        (draft, failedSave) = (document, nil)
    }

    // --- [PREVIEW]

    fileprivate func followPreview() async { _ = await Self.previews.outcome(for: ObjectIdentifier(self)) { await self.observePreview() } }

    private func observePreview() async {
        let current = UUID()
        activation = Task.isCancelled ? activation : current
        switch await Result(catching: { () async throws(InterfaceError) in
            try InterfaceError.checkCancellation()
            return try await store.updates()
        }) {
        case .failure(let error): publish(.failure(error), during: current)
        case .success(let updates):
            await combineLatest(Observations { self.draft }, updates.results()).prefix { _ in !Task.isCancelled }.forEach { document, update in
                switch update {
                case .failure(let error): publish(.failure(error), during: current)
                case .success(let catalog) where document == draft: publish(.success(await Self.resolve(document, in: catalog)), during: current)
                case .success: ()
                }
            }
        }
    }

    private func publish(_ reading: Result<Reading, InterfaceError>, during current: UUID) {
        switch reading {
        case _ where Task.isCancelled || activation != current: ()
        case .failure(let error): observationFailure = error
        case .success(let reading) where reading.document == draft:
            preview = reading.resolution.success ?? preview
            invalid = reading.resolution.failure.map { (reading.document, $0) }
            (parent, parentThemes, observationFailure) = (reading.parent, reading.parents, nil)
        case .success: ()
        }
    }

    @concurrent private static func resolve(_ document: ThemeDocument, in catalog: ThemeStore.Catalog) async -> Reading {
        let children = Dictionary(grouping: catalog.themes.keys) { id in catalog.entries[id]?.document.parent }
        let excluded = Set(
            sequence(first: [document.id]) { level in
                let next = level.flatMap { children[$0] ?? [] }
                return next.isEmpty ? nil : next
            }.joined())
        let parents = catalog.ordered.compactMap { excluded.contains($0.document.id) ? nil : $0.document }
        let savedResolution = catalog.entries[document.id]?.document == document ? catalog.resolutions[document.id] : nil
        let resolution = savedResolution ?? Result { () throws(InterfaceError) in try document.resolve { id in catalog.entries[id]?.document } }
        let parent = document.parent.flatMap { id in catalog.resolutions[id]?.success }
        return Reading(document: document, resolution: resolution, parent: parent, parents: parents)
    }
}

private struct ThemePreviewModifier: ViewModifier {
    let session: ThemeEditorSession

    func body(content: Content) -> some View { content.modifier(ThemeDocumentModifier(document: session.preview)).task(id: ObjectIdentifier(session)) { await session.followPreview() } }
}

private struct StoredThemeModifier: ViewModifier {
    private struct Selection: Hashable {
        let store: ObjectIdentifier
        let document: UUID
    }

    let document: UUID?
    let store: ThemeStore
    let onFailure: (@MainActor (InterfaceError) -> Void)?

    @State private var applied: (selection: Selection, theme: ThemeDocument.Resolved?, failure: InterfaceError?)?

    func body(content: Content) -> some View {
        let selection = document.map { document in Selection(store: ObjectIdentifier(store), document: document) }
        let shown = applied.flatMap { $0.selection == selection ? $0 : nil }
        return content.modifier(ThemeDocumentModifier(document: shown?.theme)).onChange(of: shown?.failure?.reason) {
            switch shown?.failure {
            case let failure?: onFailure?(failure)
            case nil: ()
            }
        }.task(id: selection) {
            switch selection {
            case let selection?: await follow(selection)
            case nil: applied = nil
            }
        }
    }

    private func follow(_ selection: Selection) async {
        let ended = await Result { () async throws(InterfaceError) in
            try await store.updates().forEach { catalog in receive(catalog.resolutions[selection.document] ?? .failure(.staleDocument(selection.document)), for: selection) }
        }
        switch ended {
        case .success: ()
        case .failure(let error): receive(.failure(error), for: selection)
        }
    }

    private func receive(_ outcome: Result<ThemeDocument.Resolved, InterfaceError>, for selection: Selection) {
        let held = applied.flatMap { $0.selection == selection ? $0.theme : nil }
        applied = Task.isCancelled ? applied : (selection, outcome.success ?? held, outcome.failure)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func themeDocument(_ session: ThemeEditorSession) -> some View { modifier(ThemePreviewModifier(session: session)) }

    public func themeDocument(_ id: UUID?, in store: ThemeStore, onFailure: (@MainActor (InterfaceError) -> Void)? = nil) -> some View {
        modifier(StoredThemeModifier(document: id, store: store, onFailure: onFailure))
    }
}
