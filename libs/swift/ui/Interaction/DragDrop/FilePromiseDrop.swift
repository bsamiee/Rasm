public import AppKit
public import Foundation
public import SwiftUI
import UniformTypeIdentifiers

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class FilePromiseDropReceiver: NSView {
    // --- [STATE]

    public var policy = FileDropPolicy() {
        didSet {
            if oldValue != policy { admission = nil }
        }
    }

    public var isDropEnabled = true
    public var promiseDestination: URL?
    public var reportTarget: (@MainActor (Bool) -> Void)?
    public var importFiles: (@MainActor ([URL]) -> Bool)?

    private var admission: (sequence: Int, accepted: IndexSet)?
    private var hiddenPreviews: [Int: () -> [NSDraggingImageComponent]] = [:]
    private let promiseQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.rasm.interaction.file-promise"
        return queue
    }()

    private var receiveTasks: [UUID: Task<Void, Never>] = [:]

    isolated deinit {
        for task in receiveTasks.values { task.cancel() }
        receiveTasks.removeAll()
        promiseQueue.cancelAllOperations()
    }

    // --- [REGISTRATION]

    public func registerForFileAndPromiseDrops() {
        let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map(NSPasteboard.PasteboardType.init(rawValue:))
        registerForDraggedTypes([.fileURL] + promiseTypes)
    }

    // --- [NSDRAGGING_DESTINATION]

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        admission = nil
        hiddenPreviews.removeAll()
        return draggingUpdated(sender)
    }

    public override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let accepted = isDropEnabled && sender.draggingSourceOperationMask.contains(.copy) ? acceptedIndices(in: sender) : IndexSet()
        let admitted = !accepted.isEmpty
        if admitted { sender.numberOfValidItemsForDrop = accepted.count }
        reportTarget?(admitted)
        return admitted ? .copy : []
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
        receiveFilePromises(acceptedPromises)
        return true
    }

    // --- [RESOLUTION]

    private func acceptedIndices(in sender: any NSDraggingInfo) -> IndexSet {
        let sequence = sender.draggingSequenceNumber
        if let admission, admission.sequence == sequence { return admission.accepted }
        let extracted = draggingCandidates(in: sender)
        let urlIndices = policy.withAcceptedFiles(extracted.urls, url: \.url) { entries in
            IndexSet(entries.map(\.index))
        }
        let promiseIndices = IndexSet(acceptedPromiseReceivers(from: extracted.promises).map(\.index))
        let combined = policy.allowsMultiple ? urlIndices.union(promiseIndices) : IndexSet(urlIndices.union(promiseIndices).prefix(1))
        admission = (sequence, combined)
        return combined
    }

    private func acceptedPromiseReceivers(
        from candidates: [(index: Int, receiver: NSFilePromiseReceiver)]
    ) -> [(index: Int, receiver: NSFilePromiseReceiver)] {
        let matching = candidates.filter { candidate in
            candidate.receiver.fileTypes.contains { rawType in
                policy.accepts(contentType: UTType(rawType))
            }
        }
        return policy.allowsMultiple ? matching : Array(matching.prefix(1))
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

    private func receiveFilePromises(_ items: [(index: Int, receiver: NSFilePromiseReceiver)]) {
        let destination =
            promiseDestination
            ?? FileManager.default.temporaryDirectory.appending(path: "FilePromises-\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        } catch {
            return
        }

        let receivers = items.map(\.receiver)
        let queue = promiseQueue
        let taskID = UUID()
        let (stream, continuation) = AsyncStream<URL?>.makeStream()
        for receiver in receivers {
            receiver.receivePromisedFiles(atDestination: destination, options: [:], operationQueue: queue) { url, error in
                continuation.yield(error == nil ? url : nil)
            }
        }
        let expectedCount = receivers.count
        let task = Task { @MainActor [weak self] in
            defer { self?.receiveTasks.removeValue(forKey: taskID) }
            let collected = await Self.collectDelivered(from: stream, count: expectedCount)
            continuation.finish()
            guard !Task.isCancelled, let self, !collected.isEmpty else { return }
            let filtered = policy.accepted(collected)
            if !filtered.isEmpty {
                _ = importFiles?(filtered)
            }
        }
        receiveTasks[taskID] = task
    }

    private nonisolated static func collectDelivered(from stream: AsyncStream<URL?>, count: Int) async -> [URL] {
        var urls: [URL] = []
        urls.reserveCapacity(count)
        for await case let url? in stream.prefix(count) {
            urls.append(url)
        }
        return urls
    }

    private func clearTarget() {
        admission = nil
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
        receiver.reportTarget = nil
        receiver.importFiles = nil
        receiver.unregisterDraggedTypes()
    }
}
