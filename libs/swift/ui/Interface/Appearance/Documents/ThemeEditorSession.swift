internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
public import Foundation
internal import Observation
public import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable public final class ThemeEditorSession {
    public enum Source: Sendable {
        case document(ThemeDocument)
        case saved(ThemeStore.SavedDocument)

        var document: ThemeDocument {
            switch self {
            case .document(let document): document
            case .saved(let entry): entry.document
            }
        }
    }

    public private(set) var draft: ThemeDocument
    public var preview: ThemeDocument.Resolved? { validation?[case: \.success] }
    public var validationError: InterfaceError? { observationFailure ?? validation?[case: \.failure] }
    public let undoManager = UndoManager()

    private(set) var parentThemes: [ThemeDocument] = []
    private let store: ThemeStore
    private var source: Source
    private var saving: ThemeDocument?
    private var validation: Result<ThemeDocument.Resolved, InterfaceError>?
    private var observationFailure: InterfaceError?

    public init(_ source: Source, in store: ThemeStore) {
        self.source = source
        self.store = store
        draft = source.document
        undoManager.groupsByEvent = false
    }

    public var hasChanges: Bool { draft != source.document }
    public var isSaving: Bool { saving != nil }

    public func edit(_ name: String? = nil, _ change: (inout ThemeDocument) -> Void) {
        var next = draft
        change(&next)
        switch (next.id, next) {
        case (draft.id, draft): break
        case (draft.id, _): restore(next, action: name)
        default: break
        }
    }

    public func discardChanges() {
        undoManager.removeAllActions(withTarget: self)
        draft = source.document
    }

    @discardableResult public func save() async throws(InterfaceError) -> ThemeStore.SavedDocument {
        let submitted =
            switch saving {
            case let pending?: throw InterfaceError(.saveInProgress(pending.id))
            case nil: draft
            }
        saving = submitted
        defer { saving = nil }
        let entry = try await Result { () async throws(InterfaceError) in
            switch source {
            case .document: try await store.create(submitted)
            case .saved(let original): try await store.update(submitted, replacing: original)
            }
        }.get()
        source = .saved(entry)
        return entry
    }

    fileprivate func observePreview() async {
        switch await Result(catching: { () async throws(InterfaceError) in try await store.updates() }) {
        case .failure(let error) where !Task.isCancelled: observationFailure = error
        case .failure: break
        case .success(let updates):
            await combineLatest(Observations { self.draft }, updates).forEach { document, update in
                switch (Task.isCancelled, document == draft, update) {
                case (false, _, .failure(let error)): observationFailure = error
                case (false, true, .success(let catalog)):
                    let (resolution, parents) = await Self.resolve(document, in: catalog)
                    switch document {
                    case draft where !Task.isCancelled:
                        parentThemes = parents
                        validation = resolution
                        observationFailure = nil
                    default: break
                    }
                case (true, _, _), (false, false, _): break
                }
            }
        }
    }

    @concurrent private static func resolve(_ document: ThemeDocument, in catalog: ThemeStore.Catalog) async -> (Result<ThemeDocument.Resolved, InterfaceError>, [ThemeDocument]) {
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
        return (savedResolution ?? Result { () throws(InterfaceError) in try document.resolve { id in catalog.entries[id]?.document } }, parents.sorted(using: order))
    }

    private func restore(_ document: ThemeDocument, action: String?) {
        let inverse = draft
        let manualGroup = undoManager.isUndoing || undoManager.isRedoing ? nil : undoManager
        manualGroup?.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { session in session.restore(inverse, action: action) }
        switch action {
        case let action?: undoManager.setActionName(action)
        case nil: break
        }
        manualGroup?.endUndoGrouping()
        draft = document
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct ThemePreviewModifier: ViewModifier {
    let session: ThemeEditorSession

    func body(content: Content) -> some View { content.modifier(ThemeDocumentModifier(document: session.preview)).task(id: ObjectIdentifier(session)) { await session.observePreview() } }
}

private struct StoredThemeModifier: ViewModifier {
    let document: UUID?
    let store: ThemeStore
    let onFailure: (@MainActor (InterfaceError) -> Void)?

    @State private var selection: (store: ObjectIdentifier, catalog: ThemeStore.Catalog?, failure: InterfaceError?)?

    func body(content: Content) -> some View {
        let identity = ObjectIdentifier(store)
        let snapshot = selection.flatMap { $0.store == identity ? $0 : nil }
        let resolution = snapshot?.catalog.flatMap { catalog in document.map { id in catalog.resolutions[id] ?? .failure(.init(.staleDocument(id))) } }
        let failure = snapshot?.failure ?? resolution?[case: \.failure]
        return content.modifier(ThemeDocumentModifier(document: resolution?[case: \.success])).onChange(of: failure?.reason.case, initial: true) { _, _ in
            switch (failure, onFailure) {
            case (let failure?, let onFailure?): onFailure(failure)
            default: break
            }
        }.task(id: identity) {
            switch await Result(catching: { () async throws(InterfaceError) in try await store.updates() }) {
            case .failure(let error) where !Task.isCancelled: selection = (identity, snapshot?.catalog, error)
            case .failure: break
            case .success(let updates):
                await updates.forEach { update in
                    switch (Task.isCancelled, update) {
                    case (false, .success(let catalog)): selection = (identity, catalog, nil)
                    case (false, .failure(let error)): selection = (identity, selection?.catalog, error)
                    case (true, _): break
                    }
                }
            }
        }
    }
}

extension View {
    public func themeDocument(_ session: ThemeEditorSession) -> some View { modifier(ThemePreviewModifier(session: session)) }

    public func themeDocument(_ id: UUID?, in store: ThemeStore, onFailure: (@MainActor (InterfaceError) -> Void)? = nil) -> some View {
        modifier(StoredThemeModifier(document: id, store: store, onFailure: onFailure))
    }
}
