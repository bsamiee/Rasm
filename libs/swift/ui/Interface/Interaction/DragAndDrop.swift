internal import AppKit
public import Foundation
public import SwiftUI
public import UniformTypeIdentifiers

// --- [MODELS] ----------------------------------------------------------------------------

public struct FileDropPolicy: Equatable, Sendable {
    public let allowedContentTypes: [UTType]
    public let allowsDirectories: Bool
    public let allowsMultiple: Bool

    public init(
        allowedContentTypes: [UTType] = [],
        allowsDirectories: Bool = false,
        allowsMultiple: Bool = true,
    ) {
        self.allowedContentTypes = allowedContentTypes
        self.allowsDirectories = allowsDirectories
        self.allowsMultiple = allowsMultiple
    }

    public func accepted(_ urls: [URL]) -> [URL] {
        acceptedItems(urls, url: { $0 })
    }

    private func acceptedItems<Item>(_ items: [Item], url: @escaping (Item) -> URL) -> [Item] {
        let matches = items.lazy.filter { item in
            let url = url(item)
            guard url.isFileURL,
                let info = try? url.resourceValues(
                    forKeys: [.isRegularFileKey, .isDirectoryKey, .isPackageKey, .contentTypeKey]
                )
            else { return false }
            let isPackage = info.isPackage == true || info.contentType?.conforms(to: .package) == true
            if info.isDirectory == true, !isPackage { return allowsDirectories }
            guard info.isRegularFile == true || (info.isDirectory == true && isPackage) else { return false }
            guard !allowedContentTypes.isEmpty else { return true }
            guard let type = info.contentType else { return false }
            return allowedContentTypes.contains { type.conforms(to: $0) }
        }
        if allowsMultiple { return Array(matches) }
        return matches.first.map { [$0] } ?? []
    }

    fileprivate var selectableTypes: [UTType] {
        let files = allowedContentTypes.isEmpty ? [.data, .package] : allowedContentTypes
        return allowsDirectories ? files + [.directory] : files
    }

    fileprivate func withAcceptedFiles<Item, Value>(_ items: [Item], url: @escaping (Item) -> URL, _ apply: ([Item]) -> Value) -> Value {
        let accessed = items.compactMap { item -> URL? in
            let file = url(item)
            return file.isFileURL && file.startAccessingSecurityScopedResource() ? file : nil
        }
        defer {
            for url in accessed { url.stopAccessingSecurityScopedResource() }
        }
        return apply(acceptedItems(items, url: url))
    }
}

// --- [SERVICES] --------------------------------------------------------------------------

private final class FileDropReceiver: NSView {
    var policy = FileDropPolicy() {
        didSet {
            if oldValue != policy { admission = nil }
        }
    }
    var isEnabled = true
    var reportTarget: (@MainActor (Bool) -> Void)?
    var importFiles: (@MainActor ([URL]) -> Bool)?

    private var admission: (sequence: Int, accepted: IndexSet)?
    private var hiddenPreviews: [Int: () -> [NSDraggingImageComponent]] = [:]

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        admission = nil
        hiddenPreviews.removeAll()
        return draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let accepted = isEnabled && sender.draggingSourceOperationMask.contains(.copy) ? acceptedItems(in: sender) : IndexSet()
        let admitted = !accepted.isEmpty
        if admitted { sender.numberOfValidItemsForDrop = accepted.count }
        reportTarget?(admitted)
        return admitted ? .copy : []
    }

    override func draggingExited(_: (any NSDraggingInfo)?) { clearTarget() }

    override func draggingEnded(_: any NSDraggingInfo) { clearTarget() }

    override func wantsPeriodicDraggingUpdates() -> Bool { false }

    override func updateDraggingItemsForDrag(_ sender: (any NSDraggingInfo)?) {
        guard let sender, isEnabled, sender.draggingSourceOperationMask.contains(.copy) else { return }
        let accepted = acceptedItems(in: sender)
        guard !accepted.isEmpty else { return }
        unsafe sender.enumerateDraggingItems(options: .clearNonenumeratedImages, for: self, classes: [NSURL.self], searchOptions: [.urlReadingFileURLsOnly: true]) {
            item,
            index,
            _ in
            if accepted.contains(index) {
                if let preview = self.hiddenPreviews.removeValue(forKey: index) { item.imageComponentsProvider = preview }
            } else if let preview = item.imageComponentsProvider {
                self.hiddenPreviews[index] = preview
                item.imageComponentsProvider = nil
            }
        }
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { clearTarget() }
        guard isEnabled, sender.draggingSourceOperationMask.contains(.copy) else { return false }
        return importFiles?(fileItems(in: sender).map(\.url)) == true
    }

    private func acceptedItems(in sender: any NSDraggingInfo) -> IndexSet {
        let sequence = sender.draggingSequenceNumber
        if let admission, admission.sequence == sequence { return admission.accepted }
        let accepted = policy.withAcceptedFiles(fileItems(in: sender), url: \.url) { files in IndexSet(files.lazy.map(\.index)) }
        admission = (sequence, accepted)
        return accepted
    }

    private func fileItems(in sender: any NSDraggingInfo) -> [(index: Int, url: URL)] {
        var items: [(index: Int, url: URL)] = []
        unsafe sender.enumerateDraggingItems(options: [], for: self, classes: [NSURL.self], searchOptions: [.urlReadingFileURLsOnly: true]) {
            item,
            index,
            _ in
            if let url = item.item as? URL { items.append((index, url)) }
        }
        return items
    }

    private func clearTarget() {
        admission = nil
        hiddenPreviews.removeAll()
        reportTarget?(false)
    }
}

// --- [OPERATIONS] ------------------------------------------------------------------------

extension ReorderDifference where ItemID: Hashable, CollectionID == ReorderableSingleCollectionIdentifier {
    public func move(in ids: [ItemID]) -> (from: IndexSet, to: Int)? {
        let moving = Set(sources)
        guard !moving.isEmpty, moving.count == sources.count else { return nil }
        let available = Set(ids)
        guard available.count == ids.count, moving.isSubset(of: available) else { return nil }

        let destinationOffset: Int
        switch destination.position {
            case .before(let anchor):
                guard !moving.contains(anchor), let index = ids.firstIndex(of: anchor) else { return nil }
                destinationOffset = index
            case .end:
                destinationOffset = ids.endIndex
        }

        let offsets = IndexSet(ids.indices.lazy.filter { moving.contains(ids[$0]) })
        if let range = offsets.rangeView.first,
            range.count == offsets.count, range.upperBound == destinationOffset
        {
            return nil
        }
        return (offsets, destinationOffset)
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct FileDropZone<Label: View>: View {
    // --- [CONFIGURATION]

    private let policy: FileDropPolicy
    private let allowsBrowsing: Bool
    private let onImport: ([URL]) -> Void
    private let label: Label

    public init(
        policy: FileDropPolicy = .init(),
        allowsBrowsing: Bool = true,
        onImport: @escaping ([URL]) -> Void,
        @ContentBuilder label: () -> Label,
    ) {
        self.policy = policy
        self.allowsBrowsing = allowsBrowsing
        self.onImport = onImport
        self.label = label()
    }

    // --- [PRESENTATION]

    @Environment(\.interfaceTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.pixelLength) private var pixelLength

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: theme.metrics.cornerRadius ?? 8)
        VStack(spacing: theme.metrics.itemSpacing) {
            label
            if allowsBrowsing {
                Button {
                    isBrowsing = true
                } label: {
                    Text("Browse", bundle: .module)
                }
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(theme.metrics.contentPadding ?? 12)
        .background {
            FileDropTarget(
                policy: policy,
                isEnabled: canDrop,
                reportTarget: { targeted in
                    if isTargeted != targeted { isTargeted = targeted }
                },
                importFiles: importFiles,
            )
            .accessibilityHidden(true)
        }
        .overlay {
            shape.strokeBorder(
                showsDropTarget ? Color.accentColor : Color.secondary,
                style: StrokeStyle(lineWidth: pixelLength, dash: showsDropTarget ? [] : [4, 4]),
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .contentShape(shape)
        .accessibilityElement(children: .contain)
        .onChange(of: canDrop) { _, enabled in
            if !enabled { isTargeted = false }
        }
        .fileImporter(
            isPresented: $isBrowsing,
            allowedContentTypes: policy.selectableTypes,
            allowsMultipleSelection: policy.allowsMultiple,
        ) { result in
            if canBrowse, case .success(let urls) = result { importFiles(urls) }
        }
        .onChange(of: canBrowse) { _, enabled in
            if !enabled { isBrowsing = false }
        }
        .onDisappear {
            isTargeted = false
            isBrowsing = false
        }
    }

    // --- [DROP_SESSION]

    @State private var isTargeted = false
    private var canDrop: Bool { isEnabled && !isBrowsing }
    private var showsDropTarget: Bool { canDrop && isTargeted }

    // --- [FILE_IMPORT]

    @State private var isBrowsing = false
    private var canBrowse: Bool { isEnabled && allowsBrowsing }

    @discardableResult
    private func importFiles(_ urls: [URL]) -> Bool {
        policy.withAcceptedFiles(urls, url: \.self) { accepted in
            guard !accepted.isEmpty else { return false }
            onImport(accepted)
            return true
        }
    }
}

private struct FileDropTarget: NSViewRepresentable {
    let policy: FileDropPolicy
    let isEnabled: Bool
    let reportTarget: @MainActor (Bool) -> Void
    let importFiles: @MainActor ([URL]) -> Bool

    func makeNSView(context _: Context) -> FileDropReceiver {
        let receiver = FileDropReceiver()
        receiver.registerForDraggedTypes([.fileURL])
        return receiver
    }

    func updateNSView(_ receiver: FileDropReceiver, context _: Context) {
        receiver.policy = policy
        receiver.isEnabled = isEnabled
        receiver.reportTarget = reportTarget
        receiver.importFiles = importFiles
    }

    static func dismantleNSView(_ receiver: FileDropReceiver, coordinator _: Void) {
        receiver.reportTarget = nil
        receiver.importFiles = nil
        receiver.unregisterDraggedTypes()
    }
}
