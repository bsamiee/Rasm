internal import AsyncAlgorithms
internal import CasePathsCore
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

    public private(set) var draft: ThemeDocument

    private(set) var parentThemes: [ThemeDocument] = []
    private(set) var parent: ThemeDocument.Resolved?
    private let store: ThemeStore
    private var source: Source
    private var saving: ThemeDocument?
    private var savedDraft: ThemeDocument?
    private var validation: Result<ThemeDocument.Resolved, InterfaceError>?
    private var observationFailure: InterfaceError?

    public init(_ source: Source, in store: ThemeStore) {
        self.source = source
        self.store = store
        draft = source.document
    }

    public var preview: ThemeDocument.Resolved? { validation?[case: \.success] }
    public var validationError: InterfaceError? { observationFailure ?? validation?[case: \.failure] }
    public var hasChanges: Bool { draft != source.document }
    public var isSaving: Bool { saving != nil }

    public func edit(_ name: String? = nil, undoManager: UndoManager? = nil, _ change: (inout ThemeDocument) -> Void) {
        var next = draft
        change(&next)
        switch next.id {
        case draft.id where next != draft: restore(next, action: name, undoManager: undoManager)
        default: break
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
        case nil: break
        }
        draft = document
    }

    public func discardChanges(undoManager: UndoManager? = nil) {
        undoManager?.removeAllActions(withTarget: self)
        draft = source.document
    }

    @discardableResult public func save() async throws(InterfaceError) -> ThemeStore.Entry {
        let submitted =
            switch saving {
            case let pending?: throw InterfaceError.saveInProgress(pending.id)
            case nil: draft
            }
        saving = submitted
        defer { saving = nil }
        let original: ThemeStore.Entry? =
            switch source {
            case .document: nil
            case .saved(let entry): entry
            }
        let entry = try await store.save(submitted, replacing: original)
        (savedDraft, draft) = draft == submitted ? (nil, entry.document) : (submitted, draft)
        source = .saved(entry)
        return entry
    }

    fileprivate func observePreview() async {
        switch await Result(catching: { () async throws(InterfaceError) in try await store.updates() }) {
        case .failure(let error) where !Task.isCancelled: observationFailure = error
        case .failure: break
        case .success(let updates):
            await combineLatest(Observations { self.draft }, updates.results()).forEach { document, update in
                switch (Task.isCancelled, document == draft, update) {
                case (false, _, .failure(let error)): observationFailure = error
                case (false, true, .success(let catalog)):
                    let (resolution, followed, parents) = await Self.resolve(document, in: catalog)
                    switch document {
                    case draft where !Task.isCancelled:
                        (parent, parentThemes) = (followed, parents)
                        validation = resolution
                        observationFailure = nil
                    default: break
                    }
                case (true, _, _), (false, false, _): break
                }
            }
        }
    }

    @concurrent private static func resolve(
        _ document: ThemeDocument, in catalog: ThemeStore.Catalog
    ) async -> (Result<ThemeDocument.Resolved, InterfaceError>, ThemeDocument.Resolved?, [ThemeDocument]) {
        let themes = catalog.themes
        let children = Dictionary(grouping: themes.keys) { id in catalog.entries[id]?.document.parent }
        let excluded = Set(
            sequence(first: [document.id]) { level in
                let next = level.flatMap { children[$0] ?? [] }
                return next.isEmpty ? nil : next
            }.joined())
        let parents = themes.values.lazy.map(\.document).filter { !excluded.contains($0.id) }
        let order = [KeyPathComparator(\ThemeDocument.name, comparator: .localizedStandard), KeyPathComparator(\.id.uuidString)]
        let savedResolution = catalog.entries[document.id]?.document == document ? catalog.resolutions[document.id] : nil
        let resolution = savedResolution ?? Result { () throws(InterfaceError) in try document.resolve { id in catalog.entries[id]?.document } }
        return (resolution, document.parent.flatMap { id in catalog.resolutions[id]?[case: \.success] }, parents.sorted(using: order))
    }
}

private struct ThemePreviewModifier: ViewModifier {
    let session: ThemeEditorSession

    func body(content: Content) -> some View { content.modifier(ThemeDocumentModifier(document: session.preview)).task(id: ObjectIdentifier(session)) { await session.observePreview() } }
}

private struct StoredThemeModifier: ViewModifier {
    private struct Failure: Equatable {
        let store: ObjectIdentifier
        let document: UUID?
        let reason: ErrorReason
    }

    let document: UUID?
    let store: ThemeStore
    let onFailure: (@MainActor (InterfaceError) -> Void)?

    @State private var selection: (store: ObjectIdentifier, catalog: ThemeStore.Catalog?, failure: InterfaceError?)?

    func body(content: Content) -> some View {
        let identity = ObjectIdentifier(store)
        let snapshot = selection.flatMap { $0.store == identity ? $0 : nil }
        let resolution = snapshot?.catalog.flatMap { catalog in document.map { id in catalog.resolutions[id] ?? .failure(.staleDocument(id)) } }
        let failure = snapshot?.failure ?? resolution?[case: \.failure]
        let report = failure.map { error in (id: Failure(store: identity, document: document, reason: error.reason), send: { onFailure?(error) }) }
        return content.modifier(ThemeDocumentModifier(document: resolution?[case: \.success])).onChange(of: report?.id, initial: true) { report?.send() }.task(id: identity) {
            let observed = await Result { () async throws(InterfaceError) in try await store.updates().forEach { catalog in selection = Task.isCancelled ? selection : (identity, catalog, nil) } }
            switch observed {
            case .failure(let error) where !Task.isCancelled: selection = (identity, selection.flatMap { held in held.store == identity ? held.catalog : nil }, error)
            case .success, .failure: break
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func themeDocument(_ session: ThemeEditorSession) -> some View { modifier(ThemePreviewModifier(session: session)) }

    public func themeDocument(_ id: UUID?, in store: ThemeStore, onFailure: (@MainActor (InterfaceError) -> Void)? = nil) -> some View {
        modifier(StoredThemeModifier(document: id, store: store, onFailure: onFailure))
    }
}
