public import Encoding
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
    public private(set) var preview: ThemeDocument.Resolved?
    public private(set) var validationError: DomainError<ThemeReason>?
    public let undoManager = UndoManager()

    private let store: ThemeStore
    private var source: Source
    private var saving: ThemeDocument?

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
        validationError = nil
    }

    @discardableResult public func save() async throws(DomainError<ThemeReason>) -> ThemeStore.SavedDocument {
        let submitted =
            switch saving {
            case let pending?: throw DomainError<ThemeReason>(document: pending.id, reason: .saveInProgress(pending.id))
            case nil: draft
            }
        saving = submitted
        defer { saving = nil }
        let entry = try await Result { () async throws(DomainError<ThemeReason>) in
            switch source {
            case .document: try await store.create(submitted)
            case .saved(let original): try await store.update(submitted, replacing: original)
            }
        }.get()
        source = .saved(entry)
        return entry
    }

    fileprivate func refreshPreview(for document: ThemeDocument) async {
        let resolution = await Self.resolve(document, in: store)
        switch (!Task.isCancelled && document == draft, resolution) {
        case (true, .success(let theme)):
            preview = theme
            validationError = nil
        case (true, .failure(let error)): validationError = error
        case (false, _): break
        }
    }

    @concurrent private static func resolve(_ document: ThemeDocument, in store: ThemeStore) async -> Result<ThemeDocument.Resolved, DomainError<ThemeReason>> {
        await Result { () async throws(DomainError<ThemeReason>) in
            let catalog = try await store.read()
            return try document.resolve { id in catalog.entries[id]?.document }
        }
    }

    private func restore(_ document: ThemeDocument, action: String?) {
        let inverse = draft
        let manualGroup = undoManager.isUndoing || undoManager.isRedoing ? nil : undoManager
        manualGroup?.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { session in session.restore(inverse, action: action) }
        _ = action.map(undoManager.setActionName)
        manualGroup?.endUndoGrouping()
        draft = document
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct ThemePreviewModifier: ViewModifier {
    let session: ThemeEditorSession

    func body(content: Content) -> some View {
        let draft = session.draft
        return content.modifier(ThemeDocumentModifier(document: session.preview)).task(id: draft) { await session.refreshPreview(for: draft) }
    }
}

private struct StoredThemeModifier: ViewModifier {
    let document: UUID?
    let store: ThemeStore
    let onFailure: (@MainActor (DomainError<ThemeReason>) -> Void)?

    @State private var selection: (store: ObjectIdentifier, catalog: ThemeStore.Catalog)?

    func body(content: Content) -> some View {
        let identity = ObjectIdentifier(store)
        let resolved = selection.flatMap { snapshot in snapshot.store == identity ? document.flatMap { snapshot.catalog.themes[$0] } : nil }
        return content.modifier(ThemeDocumentModifier(document: resolved)).task(id: identity) {
            switch await Result(catching: { () async throws(DomainError<ThemeReason>) in try await store.updates() }) {
            case .failure(let error): onFailure?(error)
            case .success(let updates):
                await updates.forEach { update in
                    switch update {
                    case .success(let catalog): selection = (identity, catalog)
                    case .failure(let error): onFailure?(error)
                    }
                }
            }
        }
    }
}

extension View {
    public func themeDocument(_ session: ThemeEditorSession) -> some View { modifier(ThemePreviewModifier(session: session)) }

    public func themeDocument(_ id: UUID?, in store: ThemeStore, onFailure: (@MainActor (DomainError<ThemeReason>) -> Void)? = nil) -> some View {
        modifier(StoredThemeModifier(document: id, store: store, onFailure: onFailure))
    }
}
