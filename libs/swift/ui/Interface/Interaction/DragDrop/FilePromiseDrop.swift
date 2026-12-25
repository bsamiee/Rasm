internal import Algorithms
public import AppKit
internal import CasePaths
internal import Files
public import Foundation
internal import MemberwiseInit
public import SwiftUI
internal import Synchronization
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FileDropPolicy: Equatable, Hashable, Sendable {
    public var allowedContentTypes: [UTType] = []
    public var allowsDirectories: Bool = false
    public var allowsMultiple: Bool = true
    public var promiseDestination: URL? = nil

    public var selectableTypes: [UTType] {
        let files = allowedContentTypes.isEmpty ? [.data, .package] : allowedContentTypes
        return allowsDirectories ? Array((files + [.folder]).uniqued()) : files
    }

    public func accepts(_ contentType: UTType) -> Bool { selectableTypes.contains(where: contentType.conforms) || allowsDirectories && contentType == .directory }

    public func accepted(_ urls: [URL]) -> [URL] {
        let matching = urls.lazy.filter { url in
            let values = url.isFileURL ? Result(catching: { try url.resourceValues(forKeys: [.contentTypeKey]) })[case: \.success] : nil
            return values?.contentType.map(accepts) == true
        }
        return Array(matching.prefix(allowsMultiple ? urls.count : 1))
    }

    fileprivate func acceptsPromise(_ receiver: NSFilePromiseReceiver) -> Bool {
        let types = receiver.fileTypes
        return types.isEmpty ? allowedContentTypes.isEmpty : types.contains { identifier in UTType(identifier).map(accepts) == true }
    }

    @MainActor func deliver(_ urls: [URL], to receive: @MainActor ([URL]) -> Bool) -> Bool {
        urls.withSecurityScope {
            let files = accepted(urls)
            return !files.isEmpty && receive(files)
        }
    }
}

public final class FilePromise: NSFilePromiseProvider {
    private final class Writer: NSObject, NSFilePromiseProviderDelegate, Sendable {
        let fileName: String
        let write: @Sendable (URL) -> (any Error)?
        let queue = OperationQueue()

        init(fileName: String, write: @escaping @Sendable (URL) -> (any Error)?) {
            self.fileName = fileName
            self.write = write
        }

        func filePromiseProvider(_: NSFilePromiseProvider, fileNameForType _: String) -> String { fileName }

        func filePromiseProvider(_: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: ((any Error)?) -> Void) { completionHandler(write(url)) }

        func operationQueue(for _: NSFilePromiseProvider) -> OperationQueue { queue }
    }

    private let writer: Writer

    public init?<Failure: Error>(contentType: UTType, fileName: String, write: @escaping @Sendable (URL) throws(Failure) -> Void) {
        switch (contentType.conforms(to: .data) || contentType.conforms(to: .directory), fileName) {
        case (false, _), (_, ""), (_, "."), (_, ".."): return nil
        case (_, let name) where name.contains("/") || name.utf8.contains(0): return nil
        default:
            writer = Writer(fileName: fileName) { url in
                do throws(Failure) {
                    try write(url)
                    return nil
                } catch { return error }
            }
            super.init()
            fileType = contentType.identifier
            delegate = writer
        }
    }
}

public final class FilePromiseDropReceiver: NSView {
    @CasePathable @dynamicMemberLookup private enum Candidate {
        case file(URL)
        case promise(NSFilePromiseReceiver)
    }

    public var policy = FileDropPolicy() {
        didSet {
            switch oldValue == policy {
            case false:
                clearTarget()
                activeReceives.removeAll()
            case true: ()
            }
        }
    }

    public var isDropEnabled = true {
        didSet {
            switch (acceptedDrop, activeReceives.isEmpty, isDropEnabled) {
            case (.some, _, false), (_, false, false):
                clearTarget()
                activeReceives.removeAll()
            default: break
            }
        }
    }

    public var reportTarget: (@MainActor (Bool) -> Void)?
    public var importFiles: (@MainActor ([URL]) -> Bool)?

    private var acceptedDrop: (sequence: Int, indices: IndexSet)?
    private var hiddenPreviews: [Int: (item: NSDraggingItem, image: () -> [NSDraggingImageComponent])] = [:]
    private var activeReceives: Set<UUID> = []
    private var isTargeted = false
    private var lastDragUpdate: TimeInterval?

    // --- [REGISTRATION]

    public func registerForFileAndPromiseDrops() {
        let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map(NSPasteboard.PasteboardType.init(rawValue:))
        registerForDraggedTypes([.fileURL] + promiseTypes)
    }

    fileprivate func detach() {
        clearTarget()
        activeReceives.removeAll()
        reportTarget = nil
        importFiles = nil
        unregisterDraggedTypes()
    }

    // --- [DRAGGING]

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        clearTarget()
        return draggingUpdated(sender)
    }

    public override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let accepted = acceptedIndices(in: sender)
        let targeted = !accepted.isEmpty
        sender.numberOfValidItemsForDrop = accepted.count
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = lastDragUpdate.map { now - $0 } ?? 0
        lastDragUpdate = targeted ? now : nil
        let destination = targeted ? enclosingScrollView : nil
        destination?.scrollAtDragEdge(windowLocation: sender.draggingLocation, elapsed: elapsed)
        publishTarget(targeted)
        return targeted ? .copy : []
    }

    public override func draggingExited(_: (any NSDraggingInfo)?) { clearTarget() }

    public override func draggingEnded(_: any NSDraggingInfo) { clearTarget() }

    public override func wantsPeriodicDraggingUpdates() -> Bool { isTargeted && enclosingScrollView != nil }

    public override func updateDraggingItemsForDrag(_ sender: (any NSDraggingInfo)?) {
        switch sender {
        case let sender?:
            let accepted = acceptedIndices(in: sender)
            unsafe sender.enumerateDraggingItems(options: .clearNonenumeratedImages, for: self, classes: [NSFilePromiseReceiver.self, NSURL.self], searchOptions: [:]) { item, index, _ in
                switch (accepted.contains(index), item.imageComponentsProvider) {
                case (true, _):
                    switch self.hiddenPreviews.removeValue(forKey: index) {
                    case let preview?: item.imageComponentsProvider = preview.image
                    case nil: break
                    }
                case (false, let preview?) where self.hiddenPreviews[index] == nil:
                    self.hiddenPreviews[index] = (item, preview)
                    item.imageComponentsProvider = nil
                case (false, _): item.imageComponentsProvider = nil
                }
            }
        case nil: break
        }
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { clearTarget() }
        let drop = acceptsCopy(from: sender) ? sender : nil
        return drop.map { sender in
            let accepted = acceptedCandidates(in: sender)
            let urls = accepted.compactMap(\.candidate.file)
            let promises = accepted.compactMap(\.candidate.promise)
            let promisesScheduled = !promises.isEmpty && receiveFilePromises(promises)
            let directHandled = importFiles.map { importFiles in policy.deliver(urls, to: importFiles) } == true
            return directHandled || promisesScheduled
        } ?? false
    }

    private func receiveFilePromises(_ receivers: [NSFilePromiseReceiver]) -> Bool {
        let importPolicy = policy
        let destination = importPolicy.promiseDestination ?? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let temporaryDestination = importPolicy.promiseDestination == nil ? destination : nil
        switch Result(catching: { try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true) }) {
        case .failure: return false
        case .success:
            let queue = OperationQueue()
            queue.isSuspended = true
            let (stream, continuation) = AsyncStream<(index: Int, url: URL)>.makeStream()
            let remaining = Mutex(0)
            let expected = receivers.enumerated().map { entry in
                let index = entry.offset
                entry.element.receivePromisedFiles(atDestination: destination, options: [:], operationQueue: queue) { @Sendable url, error in
                    switch error {
                    case nil: _ = continuation.yield((index, url))
                    case .some: break
                    }
                    let count = remaining.withLock { callbacks in
                        callbacks -= 1
                        return callbacks
                    }
                    switch count {
                    case 0: continuation.finish()
                    default: break
                    }
                }
                return entry.element.fileNames.count
            }.reduce(0, +)
            switch expected {
            case 0:
                continuation.finish()
                queue.cancelAllOperations()
                queue.isSuspended = false
                switch temporaryDestination {
                case let temporary?: _ = Result(catching: { try FileManager.default.removeItem(at: temporary) })
                case nil: break
                }
                return false
            default: remaining.withLock { $0 = expected }
            }
            let id = UUID()
            activeReceives.insert(id)
            _ = Task.immediate { @MainActor [weak self] in
                let received = await stream.reduce(into: [(index: Int, url: URL)]()) { @Sendable files, file in files.append(file) }
                let files = Array(received.sorted { left, right in (left.index, left.url.lastPathComponent) < (right.index, right.url.lastPathComponent) }.map(\.url).uniqued())
                let active = self?.activeReceives.remove(id) != nil && self?.policy == importPolicy
                let accepted = importPolicy.accepted(files)
                let isImported = active && !accepted.isEmpty && self?.importFiles?(accepted) == true
                let handedOff: Set<URL> = isImported ? Set(accepted) : []
                switch (temporaryDestination, handedOff.first) {
                case (let temporary?, nil): _ = Result(catching: { try FileManager.default.removeItem(at: temporary) })
                case (let temporary?, .some):
                    let retainedNames = Set(handedOff.map(\.lastPathComponent))
                    let children = Result(catching: { try FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil) })[case: \.success] ?? []
                    children.filter { child in !retainedNames.contains(child.lastPathComponent) }.forEach { child in _ = Result(catching: { try FileManager.default.removeItem(at: child) }) }
                case (nil, _): break
                }
            }
            queue.isSuspended = false
            return true
        }
    }

    private func publishTarget(_ targeted: Bool) {
        let changed = targeted != isTargeted ? reportTarget : nil
        isTargeted = targeted
        changed?(targeted)
    }

    private func clearTarget() {
        acceptedDrop = nil
        lastDragUpdate = nil
        hiddenPreviews.values.forEach { preview in preview.item.imageComponentsProvider = preview.image }
        hiddenPreviews.removeAll()
        publishTarget(false)
    }

    // --- [CANDIDATES]

    private func acceptsCopy(from sender: any NSDraggingInfo) -> Bool { isDropEnabled && importFiles != nil && sender.draggingSourceOperationMask.contains(.copy) }

    private func acceptedIndices(in sender: any NSDraggingInfo) -> IndexSet {
        let sequence = sender.draggingSequenceNumber
        switch (acceptsCopy(from: sender), acceptedDrop) {
        case (false, _): return []
        case (true, let cached?) where cached.sequence == sequence: return cached.indices
        case (true, _):
            let indices = IndexSet(acceptedCandidates(in: sender).map(\.index))
            acceptedDrop = (sequence, indices)
            return indices
        }
    }

    private func acceptedCandidates(in sender: any NSDraggingInfo) -> [(index: Int, candidate: Candidate)] {
        var candidates: [(index: Int, candidate: Candidate)] = []
        unsafe sender.enumerateDraggingItems(
            options: [], for: self, classes: [NSFilePromiseReceiver.self, NSURL.self],
            searchOptions: [.urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: policy.selectableTypes.map(\.identifier)]
        ) { item, index, _ in
            switch item.item {
            case let receiver as NSFilePromiseReceiver where self.policy.acceptsPromise(receiver): candidates.append((index, .promise(receiver)))
            case let url as URL: candidates.append((index, .file(url)))
            default: break
            }
        }
        let ordered = candidates.sorted { left, right in left.index < right.index }
        return policy.allowsMultiple ? ordered : Array(ordered.prefix(1))
    }
}

private struct FilePromiseDropModifier: ViewModifier {
    let policy: FileDropPolicy
    let isEnabled: Bool
    let isTargeted: Binding<Bool>?
    let onDrop: @MainActor ([URL]) -> Bool

    @Environment(\.isEnabled) private var environmentEnabled

    func body(content: Content) -> some View {
        let active = isEnabled && environmentEnabled
        content.background { FilePromiseDropRepresentable(policy: policy, isEnabled: active, reportTarget: report, importFiles: onDrop).accessibilityHidden(true) }.onChange(of: active) { _, enabled in
            report(enabled && isTargeted?.wrappedValue == true)
        }.onDisappear { report(false) }
    }

    private func report(_ targeted: Bool) {
        switch isTargeted?.wrappedValue == targeted {
        case false: isTargeted?.wrappedValue = targeted
        case true: ()
        }
    }
}

private struct FilePromiseDropRepresentable: NSViewRepresentable {
    let policy: FileDropPolicy
    let isEnabled: Bool
    let reportTarget: @MainActor (Bool) -> Void
    let importFiles: @MainActor ([URL]) -> Bool

    func makeNSView(context _: Context) -> FilePromiseDropReceiver {
        let receiver = FilePromiseDropReceiver()
        receiver.registerForFileAndPromiseDrops()
        return receiver
    }

    func updateNSView(_ receiver: FilePromiseDropReceiver, context _: Context) {
        receiver.reportTarget = reportTarget
        receiver.policy = policy
        receiver.isDropEnabled = isEnabled
        receiver.importFiles = importFiles
    }

    static func dismantleNSView(_ receiver: FilePromiseDropReceiver, coordinator _: Void) { receiver.detach() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DropSession {
    public func fileDropConfiguration(allowedOperationWhenLocal: DropOperation = .move, allowedOperationWhenExternal: DropOperation = .copy, policy: FileDropPolicy = .init()) -> DropConfiguration {
        let operation = localSession == nil ? allowedOperationWhenExternal : allowedOperationWhenLocal
        var configuration = DropConfiguration(operation: itemsCount > 0 ? operation : .forbidden)
        configuration.acceptedItemCount = policy.allowsMultiple ? itemsCount : min(itemsCount, 1)
        return configuration
    }
}

extension View {
    public func fileDropTarget(policy: FileDropPolicy = .init(), isEnabled: Bool = true, isTargeted: Binding<Bool>? = nil, onDrop: @escaping @MainActor ([URL]) -> Bool) -> some View {
        modifier(FilePromiseDropModifier(policy: policy, isEnabled: isEnabled, isTargeted: isTargeted, onDrop: onDrop))
    }
}

extension NSScrollView {
    fileprivate func scrollAtDragEdge(windowLocation: CGPoint, elapsed: TimeInterval) {
        let clip = contentView
        let visible = clip.bounds
        let point = clip.convert(windowLocation, from: nil)
        let document = clip.documentRect
        let duration = elapsed.isFinite ? min(max(elapsed, 0), 0.1) : 0
        let trackingRegion = visible.insetBy(dx: -visible.width / 4, dy: -visible.height / 4)
        switch !document.isNull && !document.isInfinite && trackingRegion.contains(point) {
        case true:
            let origin = CGPoint(
                x: dragOrigin(at: point.x, visible: visible.minX...visible.maxX, available: document.minX...document.maxX, elapsed: duration),
                y: dragOrigin(at: point.y, visible: visible.minY...visible.maxY, available: document.minY...document.maxY, elapsed: duration))
            switch origin == visible.origin {
            case false:
                clip.scroll(to: origin)
                reflectScrolledClipView(clip)
            case true: ()
            }
        case false: ()
        }
    }

    fileprivate func dragOrigin(at point: CGFloat, visible: ClosedRange<CGFloat>, available: ClosedRange<CGFloat>, elapsed: TimeInterval) -> CGFloat {
        let origin = visible.lowerBound
        let length = visible.upperBound - origin
        let band = min(44, length / 4)
        switch band {
        case let band where band > 0 && available.upperBound - available.lowerBound > length:
            let towardStart = min(max(1 - (point - origin) / band, 0), 1)
            let towardEnd = min(max(1 - (visible.upperBound - point) / band, 0), 1)
            let delta = (towardEnd * towardEnd - towardStart * towardStart) * 2 * length * elapsed
            return delta == 0 ? origin : min(max(origin + delta, available.lowerBound), available.upperBound - length)
        default: return origin
        }
    }
}
