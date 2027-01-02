internal import Algorithms
internal import Color
internal import Concurrency
internal import Encoding
internal import Files
public import Foundation
public import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct ThemeGallery<Preview: View>: View {
    @Binding private var selection: UUID?

    private let themes: [ThemeDocument.Resolved]
    private let store: ThemeStore?
    private let minimumCardWidth: CGFloat?
    private let onEdit: (@MainActor (ThemeStore.Entry) -> Void)?
    private let preview: Preview

    public init(
        _ themes: [ThemeDocument.Resolved] = [], in store: ThemeStore? = nil, selection: Binding<UUID?>, minimumCardWidth: CGFloat? = nil, onEdit: (@MainActor (ThemeStore.Entry) -> Void)? = nil,
        @ContentBuilder preview: () -> Preview = { ThemePreview() }
    ) {
        _selection = selection
        self.themes = themes.uniqued(on: \.document.id)
        self.store = store
        self.minimumCardWidth = minimumCardWidth
        self.onEdit = onEdit
        self.preview = preview()
    }

    public var body: some View { Cards(gallery: self).id(store.map(ObjectIdentifier.init)) }

    private struct Cards: View {
        @Environment(\.theme) private var theme
        @Environment(\.undoManager) private var undoManager

        @State private var changes = GalleryChanges()
        @State private var catalog: ThemeStore.Catalog?
        @State private var versions: [UUID: (entry: ThemeStore.Entry, earlier: [(date: Date?, document: ThemeDocument)])] = [:]
        @State private var refusal: InterfaceError?
        @State private var renamed: (entry: ThemeStore.Entry, name: String)?
        @State private var exported: ThemeDocument.Resolved?
        @State private var isExporting = false
        @State private var isImporting = false

        @FocusState private var isNameFocused: Bool

        let gallery: ThemeGallery

        init(gallery: ThemeGallery) { self.gallery = gallery }

        private var store: ThemeStore? { gallery.store }
        private var library: (store: ThemeStore, catalog: ThemeStore.Catalog)? { store.flatMap { store in catalog.map { (store, $0) } } }

        var body: some View {
            let given = gallery.themes.filter { item in catalog?.themes[item.document.id] == nil }
            let column = GridItem(.adaptive(minimum: gallery.minimumCardWidth ?? theme.panels.dialogWidth.lowerBound), spacing: theme.spacing.md)
            return VStack(alignment: .leading, spacing: theme.spacing.md) {
                LazyVGrid(columns: [column], alignment: .leading, spacing: theme.spacing.md) { ForEach(chain(given, catalog?.ordered ?? []), id: \.document.id) { item in card(item) } }
                refusal.map { failure in Text(verbatim: failure.localizedDescription).textRole(.callout).foregroundStyle(.theme(.secondary)) }
                library.map { library in footer(library.store, catalog: library.catalog) }
            }.dropDestination(for: URL.self, isEnabled: store != nil) { files, _ in add(files) }.fileExporter(isPresented: $isExporting, item: exported, defaultFilename: exported?.document.name) {
                result in refusal = exported.flatMap { item in result.failure.map { error in InterfaceError.encoding(item.document.id, error) } }
            }.task {
                do throws(InterfaceError) {
                    try await store?.updates().forEach { catalog throws(InterfaceError) in
                        try InterfaceError.checkCancellation()
                        self.catalog = catalog
                        versions = versions.filter { id, version in catalog.entries[id] == version.entry }
                    }
                } catch { refusal = Task.isCancelled ? refusal : error }
            }
        }

        // --- [CARDS]

        private func card(_ item: ThemeDocument.Resolved) -> some View {
            let id = item.document.id
            let entry = catalog?.entries[id].flatMap { entry in entry.document == item.source ? entry : nil }
            let shape = theme.surfaceShape(.card)
            return VStack(alignment: .leading, spacing: theme.spacing.xs) {
                Button {
                    gallery.selection = id
                } label: {
                    gallery.preview.themeDocument(item).allowsHitTesting(false).accessibilityHidden(true).clipShape(shape).contentShape(shape)
                }.buttonStyle(.plain).accessibilityLabel(Text(verbatim: item.document.name)).selectionCue(gallery.selection == id, in: shape)
                switch renamed {
                case let editing? where editing.entry == entry:
                    TextField(LocalizedStringResource.name, text: Binding(get: { renamed?.name ?? editing.name }, set: { name in renamed = (editing.entry, name) })).focused($isNameFocused).onAppear {
                        isNameFocused = true
                    }.onExitCommand { renamed = nil }.onSubmit {
                        let save = rename
                        renamed = nil
                        save?()
                    }
                case .some, nil: Text(verbatim: item.document.name).textRole(.callout)
                }
            }.draggable(item).contextMenu { menu(item, entry: entry) }.renameAction { renamed = entry.map { ($0, $0.document.name) } }.task(id: entry) {
                switch (library?.store, entry) {
                case (let store?, let entry?):
                    let earlier = await store.versions(of: entry)
                    versions[id] = Task.isCancelled ? versions[id] : (entry, earlier)
                case (_, _): versions[id] = nil
                }
            }
        }

        private func menu(_ item: ThemeDocument.Resolved, entry: ThemeStore.Entry?) -> some View {
            Group {
                entry.map { entry in gallery.onEdit.map { edit in Button(LocalizedStringResource("Edit Theme…", bundle: .module)) { edit(entry) } } }
                entry.map { _ in RenameButton() }
                library.map { library in
                    Button(LocalizedStringResource("Duplicate", bundle: .module)) {
                        let copy = library.catalog.copy(of: entry?.document ?? item.document)
                        perform(.save(copy), named: LocalizedStringResource("Duplicate", bundle: .module), in: library.store)
                    }
                }
                Button(LocalizedStringResource("Export…", bundle: .module)) { (exported, isExporting) = (item, true) }
                library.flatMap { library in
                    entry.map { entry in
                        Group {
                            earlierVersions(of: entry, in: library.store)
                            Divider()
                            Button(LocalizedStringResource("Move to Trash", bundle: .module), role: .destructive) {
                                perform(.trash(entry), named: LocalizedStringResource("Move to Trash", bundle: .module), in: library.store)
                            }
                        }
                    }
                }
            }
        }

        private func earlierVersions(of entry: ThemeStore.Entry, in store: ThemeStore) -> some View {
            let held = versions[entry.document.id].flatMap { $0.entry == entry ? $0.earlier : nil }
            let versions = held ?? []
            return Menu(LocalizedStringResource("Earlier Versions", bundle: .module)) {
                ForEach(versions.enumerated(), id: \.offset) { _, version in
                    Button {
                        perform(.save(version.document, replacing: entry), named: LocalizedStringResource("Restore Version", bundle: .module), in: store)
                    } label: {
                        Text(verbatim: version.date.map { date in date.formatted(date: .abbreviated, time: .standard) } ?? version.document.name)
                    }.disabled(version.document == entry.document)
                }
            }.disabled(versions.isEmpty)
        }

        private func footer(_ store: ThemeStore, catalog: ThemeStore.Catalog) -> some View {
            VStack(alignment: .leading, spacing: theme.spacing.item) {
                ForEach(catalog.issues) { issue in
                    LabeledContent {
                        Button(LocalizedStringResource("Move to Trash", bundle: .module), role: .destructive) {
                            perform { () async throws(InterfaceError) in try await store.trash(issue, from: catalog) }
                        }
                    } label: {
                        Label(title: { Text(verbatim: issue.file.lastPathComponent) }, icon: { theme.symbols.warning.resolved.image })
                        Text(verbatim: issue.error.localizedDescription)
                    }
                }
                Button(LocalizedStringResource.importThemes, systemImage: theme.symbols.download.name) { isImporting = true }
            }.fileImporter(isPresented: $isImporting, allowedContentTypes: [.json, DesignTokens.contentType], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let files): add(files)
                case .failure(let error): refusal = .file(store.directory, FileError(error))
                }
            }
        }

        // --- [CHANGES]

        private func perform(_ work: @escaping @MainActor () async throws(InterfaceError) -> Void) { changes.submit(work) { error in refusal = error } }
        private func add(_ files: [URL]) { perform { () async throws(InterfaceError) in _ = try await store?.add(contentsOf: files) } }

        private var rename: (@MainActor () -> Void)? {
            switch (renamed, library) {
            case (let editing?, let library?) where editing.name != editing.entry.document.name:
                var document = editing.entry.document
                document.name = editing.name
                return { [document] in perform(.save(document, replacing: editing.entry), named: LocalizedStringResource("Rename", bundle: .module), in: library.store) }
            case (.some, .some), (nil, _), (_, nil): return nil
            }
        }

        private func perform(_ change: ThemeStore.Change, named action: LocalizedStringResource, in store: ThemeStore) {
            changes.apply(change, named: action, in: store, with: undoManager) { error in refusal = error }
        }
    }
}

@MainActor private final class GalleryChanges {
    @MainActor private final class Undo {
        private var next: ThemeStore.Change?

        init(_ change: ThemeStore.Change) { next = change }

        func step(in store: ThemeStore) async throws(InterfaceError) {
            next =
                switch next.take() {
                case let change?: try await store.apply(change)
                case nil: nil
                }
        }
    }

    private let worker: Worker<@MainActor () async -> Void>

    init() { worker = Worker { work in await work() } }

    func submit(_ work: @escaping @MainActor () async throws(InterfaceError) -> Void, report: @escaping @MainActor (InterfaceError?) -> Void) {
        worker.yield {
            do throws(InterfaceError) {
                try await work()
                report(nil)
            } catch { report(error) }
            extendLifetime(self)
        }
    }

    func apply(_ change: ThemeStore.Change, named action: LocalizedStringResource, in store: ThemeStore, with manager: UndoManager?, report: @escaping @MainActor (InterfaceError?) -> Void) {
        submit(
            { () async throws(InterfaceError) in
                let inverse = try await store.apply(change)
                self.register(Undo(inverse), named: action, in: store, with: manager, report: report)
            }, report: report)
    }

    private func register(_ undo: Undo, named action: LocalizedStringResource, in store: ThemeStore, with manager: UndoManager?, report: @escaping @MainActor (InterfaceError?) -> Void) {
        manager?.registerUndo(withTarget: undo) { [weak manager] _ in
            self.submit(
                { () async throws(InterfaceError) in
                    do throws(InterfaceError) { try await undo.step(in: store) } catch {
                        manager?.removeAllActions(withTarget: undo)
                        throw error
                    }
                }, report: report)
            self.register(undo, named: action, in: store, with: manager, report: report)
        }
        manager?.setActionName(action)
    }
}
