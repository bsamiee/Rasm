public import AppKit
public import Foundation
public import SwiftUI
internal import Synchronization
public import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

public struct FileCandidateMetadata: Equatable, Sendable {
    public let isRegularFile: Bool
    public let isDirectory: Bool
    public let isPackage: Bool
    public let contentType: UTType?

    public init(
        isRegularFile: Bool,
        isDirectory: Bool,
        isPackage: Bool,
        contentType: UTType?,
    ) {
        self.isRegularFile = isRegularFile
        self.isDirectory = isDirectory
        self.isPackage = isPackage
        self.contentType = contentType
    }

    public init?(url: URL) {
        guard url.isFileURL else { return nil }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isPackageKey, .contentTypeKey]
        do {
            let info = try url.resourceValues(forKeys: keys)
            let contentType = info.contentType
            let isPackage = info.isPackage == true || contentType?.conforms(to: .package) == true
            self.init(
                isRegularFile: info.isRegularFile == true,
                isDirectory: info.isDirectory == true,
                isPackage: isPackage,
                contentType: contentType,
            )
        } catch {
            return nil
        }
    }
}

public struct FileDropPolicy: Equatable, Hashable, Sendable {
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

    public var selectableTypes: [UTType] {
        let files = allowedContentTypes.isEmpty ? [.data, .package] : allowedContentTypes
        return allowsDirectories ? files + [.directory] : files
    }

    public func accepts(contentType: UTType?) -> Bool {
        allowedContentTypes.isEmpty
            || contentType.map { type in allowedContentTypes.contains(where: type.conforms) } == true
    }

    public func accepts(_ metadata: FileCandidateMetadata) -> Bool {
        switch (metadata.isRegularFile, metadata.isDirectory, metadata.isPackage) {
            case (_, true, false): allowsDirectories
            case (true, _, _), (_, true, true): accepts(contentType: metadata.contentType)
            case (false, false, _): false
        }
    }

    public func accepted(_ urls: [URL]) -> [URL] {
        acceptedItems(urls, url: \.self)
    }

    public func acceptedItems<Item>(_ items: [Item], url: (Item) -> URL) -> [Item] {
        func matches(_ item: Item) -> Bool {
            FileCandidateMetadata(url: url(item)).map(accepts) ?? false
        }
        return allowsMultiple ? items.filter(matches) : items.first(where: matches).map { [$0] } ?? []
    }

    public func withAcceptedFiles<Item, Value, Failure: Error>(
        _ items: [Item],
        url: (Item) -> URL,
        _ apply: ([Item]) throws(Failure) -> Value,
    ) throws(Failure) -> Value {
        let accessed = items.compactMap { item -> URL? in
            let file = url(item)
            return file.isFileURL && file.startAccessingSecurityScopedResource() ? file : nil
        }
        defer {
            for file in accessed { file.stopAccessingSecurityScopedResource() }
        }
        return try apply(acceptedItems(items, url: url))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class FilePromiseDropReceiver: NSView {
    // --- [STATE]

    public var policy = FileDropPolicy() {
        didSet {
            if oldValue != policy { acceptedDrop = nil }
        }
    }

    public var isDropEnabled = true
    public var promiseDestination: URL?
    public var reportTarget: (@MainActor (Bool) -> Void)?
    public var importFiles: (@MainActor ([URL]) -> Bool)?

    private var acceptedDrop: (sequence: Int, accepted: IndexSet)?
    private var hiddenPreviews: [Int: () -> [NSDraggingImageComponent]] = [:]
    private var receiveTasks: [UUID: Task<Void, Never>] = [:]

    isolated deinit {
        cancelReceives()
    }

    // --- [REGISTRATION]

    public func registerForFileAndPromiseDrops() {
        let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map(NSPasteboard.PasteboardType.init(rawValue:))
        registerForDraggedTypes([.fileURL] + promiseTypes)
    }

    // --- [NSDRAGGING_DESTINATION]

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        acceptedDrop = nil
        hiddenPreviews.removeAll()
        return draggingUpdated(sender)
    }

    public override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let accepted = isDropEnabled && sender.draggingSourceOperationMask.contains(.copy) ? acceptedIndices(in: sender) : IndexSet()
        let isAccepted = !accepted.isEmpty
        sender.numberOfValidItemsForDrop = accepted.count
        reportTarget?(isAccepted)
        return isAccepted ? .copy : []
    }

    public override func draggingExited(_: (any NSDraggingInfo)?) {
        clearTarget()
    }

    public override func draggingEnded(_: any NSDraggingInfo) {
        clearTarget()
    }

    public override func wantsPeriodicDraggingUpdates() -> Bool { false }

    public override func updateDraggingItemsForDrag(_ sender: (any NSDraggingInfo)?) {
        guard let sender, isDropEnabled, sender.draggingSourceOperationMask.contains(.copy) else { return }
        let accepted = acceptedIndices(in: sender)
        guard !accepted.isEmpty else { return }
        unsafe sender.enumerateDraggingItems(
            options: .clearNonenumeratedImages,
            for: self,
            classes: [NSFilePromiseReceiver.self, NSURL.self],
            searchOptions: [:],
        ) { item, index, _ in
            switch (accepted.contains(index), item.imageComponentsProvider) {
                case (true, _):
                    if let preview = self.hiddenPreviews.removeValue(forKey: index) { item.imageComponentsProvider = preview }
                case (false, let preview?):
                    self.hiddenPreviews[index] = preview
                    item.imageComponentsProvider = nil
                case (false, nil):
                    break
            }
        }
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { clearTarget() }
        guard isDropEnabled, sender.draggingSourceOperationMask.contains(.copy) else { return false }

        let accepted = acceptedIndices(in: sender)
        guard !accepted.isEmpty else { return false }

        let extracted = draggingCandidates(in: sender)
        let acceptedURLs = extracted.urls.filter { entry in accepted.contains(entry.index) }
        let acceptedPromises = extracted.promises.filter { entry in accepted.contains(entry.index) }
        let directHandled =
            !acceptedURLs.isEmpty
            && policy.withAcceptedFiles(acceptedURLs, url: \.url) { entries in
                let urls = entries.map(\.url)
                return !urls.isEmpty && (importFiles?(urls) == true)
            }

        guard !acceptedPromises.isEmpty else { return directHandled }
        return receiveFilePromises(acceptedPromises.map(\.receiver)) || directHandled
    }

    // --- [RESOLUTION]

    private func acceptedIndices(in sender: any NSDraggingInfo) -> IndexSet {
        let sequence = sender.draggingSequenceNumber
        if let acceptedDrop, acceptedDrop.sequence == sequence { return acceptedDrop.accepted }
        let extracted = draggingCandidates(in: sender)
        let urlIndices = policy.withAcceptedFiles(extracted.urls, url: \.url) { entries in
            IndexSet(entries.map(\.index))
        }
        let promiseIndices = IndexSet(
            extracted.promises.filter { candidate in
                candidate.receiver.fileTypes.contains { typeIdentifier in
                    policy.accepts(contentType: UTType(typeIdentifier))
                }
            }.map(\.index)
        )
        let combined = policy.allowsMultiple ? urlIndices.union(promiseIndices) : IndexSet(urlIndices.union(promiseIndices).prefix(1))
        acceptedDrop = (sequence, combined)
        return combined
    }

    private func draggingCandidates(
        in sender: any NSDraggingInfo
    ) -> (urls: [(index: Int, url: URL)], promises: [(index: Int, receiver: NSFilePromiseReceiver)]) {
        var urls: [(index: Int, url: URL)] = []
        var promises: [(index: Int, receiver: NSFilePromiseReceiver)] = []
        unsafe sender.enumerateDraggingItems(
            options: [],
            for: self,
            classes: [NSFilePromiseReceiver.self, NSURL.self],
            searchOptions: [:],
        ) { item, index, _ in
            switch item.item {
                case let receiver as NSFilePromiseReceiver:
                    promises.append((index, receiver))
                case let url as URL where url.isFileURL:
                    urls.append((index, url))
                default:
                    break
            }
        }
        return (urls, promises)
    }

    private func receiveFilePromises(_ receivers: [NSFilePromiseReceiver]) -> Bool {
        let ownsDestination = promiseDestination == nil
        let destination =
            promiseDestination
            ?? FileManager.default.temporaryDirectory.appending(path: "FilePromises-\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        } catch {
            return false
        }

        let receiveQueue = OperationQueue()
        receiveQueue.isSuspended = true
        let taskID = UUID()
        let (stream, continuation) = AsyncStream<URL>.makeStream()
        let remaining = Mutex(receivers.reduce(0) { count, receiver in count + max(1, receiver.fileNames.count) })
        continuation.onTermination = { termination in
            if case .cancelled = termination { receiveQueue.cancelAllOperations() }
        }
        for receiver in receivers {
            receiver.receivePromisedFiles(atDestination: destination, options: [:], operationQueue: receiveQueue) { @Sendable url, error in
                if error == nil { continuation.yield(url) }
                let isComplete = remaining.withLock { count in
                    count -= 1
                    return count == 0
                }
                if isComplete { continuation.finish() }
            }
        }
        let task = Task { @MainActor [weak self] in
            defer { self?.receiveTasks.removeValue(forKey: taskID) }
            let collected = await stream.reduce(into: [URL]()) { @Sendable urls, file in urls.append(file) }
            let accepted = Task.isCancelled ? [] : self?.policy.accepted(collected) ?? []
            let handedOff = !accepted.isEmpty && self?.importFiles?(accepted) == true
            if !handedOff, ownsDestination {
                receiveQueue.addBarrierBlock {
                    try? FileManager.default.removeItem(at: destination)
                }
            }
        }
        receiveTasks[taskID] = task
        receiveQueue.isSuspended = false
        return true
    }

    fileprivate func cancelReceives() {
        receiveTasks.values.forEach { task in task.cancel() }
        receiveTasks.removeAll()
    }

    private func clearTarget() {
        acceptedDrop = nil
        hiddenPreviews.removeAll()
        reportTarget?(false)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DropSession {
    public func fileDropConfiguration(
        allowedOperationWhenLocal: DropOperation = .move,
        allowedOperationWhenExternal: DropOperation = .copy,
        policy: FileDropPolicy = .init(),
    ) -> DropConfiguration {
        let requestedOperation = localSession == nil ? allowedOperationWhenExternal : allowedOperationWhenLocal
        guard itemsCount > 0 else { return DropConfiguration(operation: .forbidden) }
        var config = DropConfiguration(operation: requestedOperation)
        config.acceptedItemCount = policy.allowsMultiple ? itemsCount : min(itemsCount, 1)
        return config
    }
}

extension View {
    public func fileDropTarget(
        policy: FileDropPolicy = .init(),
        promiseDestination: URL? = nil,
        isEnabled: Bool = true,
        isTargeted: Binding<Bool>? = nil,
        onDrop: @escaping @MainActor ([URL]) -> Bool,
    ) -> some View {
        modifier(
            FilePromiseDropModifier(
                policy: policy,
                promiseDestination: promiseDestination,
                isEnabled: isEnabled,
                isTargeted: isTargeted,
                onDrop: onDrop,
            )
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct FilePromiseDropModifier: ViewModifier {
    let policy: FileDropPolicy
    let promiseDestination: URL?
    let isEnabled: Bool
    let isTargeted: Binding<Bool>?
    let onDrop: @MainActor ([URL]) -> Bool

    @Environment(\.isEnabled) private var environmentEnabled

    func body(content: Content) -> some View {
        let active = isEnabled && environmentEnabled
        content
            .background {
                FilePromiseDropRepresentable(
                    policy: policy,
                    promiseDestination: promiseDestination,
                    isEnabled: active,
                    reportTarget: { targeted in
                        if let isTargeted, isTargeted.wrappedValue != targeted {
                            isTargeted.wrappedValue = targeted
                        }
                    },
                    importFiles: onDrop,
                )
                .accessibilityHidden(true)
            }
            .onChange(of: active) { _, enabled in
                if !enabled, let isTargeted, isTargeted.wrappedValue {
                    isTargeted.wrappedValue = false
                }
            }
            .onDisappear {
                if let isTargeted, isTargeted.wrappedValue {
                    isTargeted.wrappedValue = false
                }
            }
    }
}

private struct FilePromiseDropRepresentable: NSViewRepresentable {
    let policy: FileDropPolicy
    let promiseDestination: URL?
    let isEnabled: Bool
    let reportTarget: @MainActor (Bool) -> Void
    let importFiles: @MainActor ([URL]) -> Bool

    func makeNSView(context _: Context) -> FilePromiseDropReceiver {
        let receiver = FilePromiseDropReceiver()
        receiver.registerForFileAndPromiseDrops()
        return receiver
    }

    func updateNSView(_ receiver: FilePromiseDropReceiver, context _: Context) {
        receiver.policy = policy
        receiver.promiseDestination = promiseDestination
        receiver.isDropEnabled = isEnabled
        receiver.reportTarget = reportTarget
        receiver.importFiles = importFiles
    }

    static func dismantleNSView(_ receiver: FilePromiseDropReceiver, coordinator _: Void) {
        receiver.cancelReceives()
        receiver.reportTarget = nil
        receiver.importFiles = nil
        receiver.unregisterDraggedTypes()
    }
}
