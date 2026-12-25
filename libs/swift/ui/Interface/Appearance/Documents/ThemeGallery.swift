internal import CasePathsCore
internal import Color
internal import Concurrency
internal import Encoding
internal import Files
public import Foundation
public import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct ThemeGallery<Preview: View>: View {
    @Environment(\.theme) private var theme
    @Environment(\.undoManager) private var undoManager

    @Binding private var selection: UUID?
    @State private var library: (store: ThemeStore, catalog: ThemeStore.Catalog)?
    @State private var versions: [UUID: [(date: Date?, document: ThemeDocument)]] = [:]
    @State private var failure: InterfaceError?
    @State private var renamed: (id: UUID, name: String)?
    @State private var exported: ThemeDocument.Resolved?
    @State private var isExporting = false
    @State private var isImporting = false
    @FocusState private var isNameFocused: Bool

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
        self.themes = themes
        self.store = store
        self.minimumCardWidth = minimumCardWidth
        self.onEdit = onEdit
        self.preview = preview()
    }

    public var body: some View {
        let stored = library?.catalog.themes ?? [:]
        let order = [KeyPathComparator(\ThemeDocument.Resolved.document.name, comparator: .localizedStandard), KeyPathComparator(\.document.id.uuidString)]
        let given = themes.filter { item in stored[item.document.id] == nil }
        let saved = stored.values.sorted(using: order)
        let column = GridItem(.adaptive(minimum: minimumCardWidth ?? theme.panels.dialogWidth.lowerBound), spacing: theme.spacing.md)
        return VStack(alignment: .leading, spacing: theme.spacing.md) {
            LazyVGrid(columns: [column], alignment: .leading, spacing: theme.spacing.md) { ForEach([given, saved].flatMap(\.self), id: \.document.id) { item in card(item) } }
            failure.map { failure in Text(verbatim: failure.localizedDescription).textRole(.callout).foregroundStyle(.theme(.secondary)) }
            library.map { library in footer(library.store, issues: library.catalog.issues) }
        }.dropDestination(for: URL.self, isEnabled: store != nil) { files, _ in add(files) }.fileExporter(isPresented: $isExporting, item: exported, defaultFilename: exported?.document.name) {
            result in failure = exported.flatMap { item in result[case: \.failure].map { error in InterfaceError.encoding(item.document.id, error) } }
        }.task(id: store.map { store in ObjectIdentifier(store) }) {
            library = nil
            do throws(InterfaceError) { try await store?.updates().forEach { catalog in library = store.map { store in (store: store, catalog: catalog) } } } catch { failure = error }
        }
    }

    // --- [CARDS]

    private func card(_ item: ThemeDocument.Resolved) -> some View {
        let id = item.document.id
        let entry = library?.catalog.entries[id]
        let shape = theme.surfaceShape(.card)
        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            Button {
                selection = id
            } label: {
                preview.themeDocument(item).allowsHitTesting(false).accessibilityHidden(true).clipShape(shape).contentShape(shape)
            }.buttonStyle(.plain).accessibilityLabel(Text(verbatim: item.document.name)).selectionCue(selection == id, in: shape)
            switch renamed {
            case let editing? where editing.id == id:
                TextField(LocalizedStringResource("Name", bundle: .module), text: Binding(get: { renamed?.name ?? editing.name }, set: { name in renamed = (id: id, name: name) })).focused(
                    $isNameFocused
                ).onAppear { isNameFocused = true }.onExitCommand { renamed = nil }.onSubmit { rename() }
            default: Text(verbatim: item.document.name).textRole(.callout)
            }
        }.draggable(item).contextMenu { menu(item, entry: entry) }.renameAction { renamed = entry.map { entry in (id: id, name: entry.document.name) } }.task(id: entry) {
            switch (library?.store, entry) {
            case (let store?, let entry?): versions[id] = await store.versions(of: entry)
            default: versions[id] = nil
            }
        }
    }

    private func menu(_ item: ThemeDocument.Resolved, entry: ThemeStore.Entry?) -> some View {
        Group {
            entry.map { entry in onEdit.map { edit in Button(LocalizedStringResource("Edit Theme…", bundle: .module)) { edit(entry) } } }
            entry.map { _ in RenameButton() }
            library.map { library in
                Button(LocalizedStringResource("Duplicate", bundle: .module)) {
                    let copy = library.catalog.copy(of: entry?.document ?? item.document)
                    replace(copy.id, with: copy, named: LocalizedStringResource("Duplicate", bundle: .module), in: library.store)
                }
            }
            Button(LocalizedStringResource("Export…", bundle: .module)) { (exported, isExporting) = (item, true) }
            library.flatMap { library in
                entry.map { entry in
                    Group {
                        earlierVersions(of: entry, in: library.store)
                        Divider()
                        Button(LocalizedStringResource("Move to Trash", bundle: .module), role: .destructive) {
                            replace(entry.document.id, with: nil, named: LocalizedStringResource("Move to Trash", bundle: .module), in: library.store)
                        }
                    }
                }
            }
        }
    }

    private func earlierVersions(of entry: ThemeStore.Entry, in store: ThemeStore) -> some View {
        let versions = versions[entry.document.id] ?? []
        return Menu(LocalizedStringResource("Earlier Versions", bundle: .module)) {
            ForEach(versions.enumerated(), id: \.offset) { _, version in
                Button {
                    replace(entry.document.id, with: version.document, named: LocalizedStringResource("Restore Version", bundle: .module), in: store)
                } label: {
                    Text(verbatim: version.date.map { date in date.formatted(date: .abbreviated, time: .standard) } ?? version.document.name)
                }
            }
        }.disabled(versions.isEmpty)
    }

    private func footer(_ store: ThemeStore, issues: [ThemeStore.Catalog.Issue]) -> some View {
        VStack(alignment: .leading, spacing: theme.spacing.item) {
            ForEach(issues) { issue in
                LabeledContent {
                    Button(LocalizedStringResource("Move to Trash", bundle: .module), role: .destructive) { perform { () async throws(InterfaceError) in try await store.trash(issue.file) } }
                } label: {
                    Label(title: { Text(verbatim: issue.file.lastPathComponent) }, icon: { Image(systemName: "exclamationmark.triangle") })
                    Text(verbatim: issue.error.localizedDescription)
                }
            }
            Button(LocalizedStringResource("Import Themes…", bundle: .module), systemImage: "square.and.arrow.down") { isImporting = true }
        }.fileImporter(isPresented: $isImporting, allowedContentTypes: [.json, DesignTokens.contentType], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let files): add(files)
            case .failure(let error): failure = .file(store.directory, FileError(error))
            }
        }
    }

    // --- [CHANGES]

    private func perform(_ work: @escaping @MainActor () async throws(InterfaceError) -> Void) {
        Task {
            do throws(InterfaceError) {
                try await work()
                failure = nil
            } catch { failure = error }
        }
    }

    private func add(_ files: [URL]) { perform { () async throws(InterfaceError) in _ = try await store?.add(contentsOf: files) } }

    private func rename() {
        let entry = renamed.flatMap { renamed in library?.catalog.entries[renamed.id] }
        switch (renamed, entry, library) {
        case (let renamed?, let entry?, let library?) where renamed.name != entry.document.name:
            var document = entry.document
            document.name = renamed.name
            replace(document.id, with: document, named: LocalizedStringResource("Rename", bundle: .module), in: library.store)
        default: break
        }
        renamed = nil
    }

    private func replace(_ id: UUID, with document: ThemeDocument?, named action: LocalizedStringResource, in store: ThemeStore) {
        let entry = library?.catalog.entries[id]
        undoManager?.registerUndo(withTarget: store) { store in replace(id, with: entry?.document, named: action, in: store) }
        undoManager?.setActionName(action)
        perform { () async throws(InterfaceError) in
            switch (document, entry) {
            case (let document?, _): try await store.save(document, replacing: entry)
            case (nil, let entry?): try await store.trash(entry.file)
            case (nil, nil): break
            }
        }
    }
}
