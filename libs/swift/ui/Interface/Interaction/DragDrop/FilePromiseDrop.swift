internal import Algorithms
public import AppKit
private import AsyncAlgorithms
internal import CasePaths
internal import Desktop
internal import Encoding
internal import Files
public import Foundation
internal import MemberwiseInit
public import SwiftUI
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FileDropPolicy: Hashable, Sendable {
    public var allowedContentTypes: [UTType] = []
    public var allowsDirectories: Bool = false
    public var allowsMultiple: Bool = true
    public var promiseDestination: URL? = nil
    public var edgeScrollRate: CGFloat = 2

    public var selectableTypes: [UTType] {
        let files = allowedContentTypes.isEmpty ? [.data, .package] : allowedContentTypes
        return allowsDirectories ? Array((files + [.folder]).uniqued()) : files
    }

    fileprivate var scopedDestination: [URL] { [promiseDestination].compactMap(\.self) }

    public func accepts(_ contentType: UTType) -> Bool { selectableTypes.contains(where: contentType.conforms) || allowsDirectories && contentType == .directory }

    public func accepted(_ urls: [URL]) -> [URL] {
        let matching = urls.lazy.filter { url in url.currentContentType().map(accepts) == true }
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

extension FileDropPolicy { @concurrent fileprivate func claimable(_ urls: [URL]) async -> [URL] { accepted(urls) } }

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

private final class FilePromiseDropReceiver: NSView {
    @CasePathable @dynamicMemberLookup fileprivate enum Candidate {
        case file(URL)
        case promise(NSFilePromiseReceiver)
    }

    private struct Drag {
        let sequence: Int
        let indices: IndexSet
        var hiddenPreviews: [Int: () -> [NSDraggingImageComponent]] = [:]
        var lastUpdate: TimeInterval?
    }

    private var policy = FileDropPolicy()
    private var isDropEnabled = true
    private var drag: Drag?

    func configure(policy: FileDropPolicy, isEnabled: Bool) {
        let keep = isEnabled && self.policy == policy
        (self.policy, isDropEnabled) = (policy, isEnabled)
        drag = keep ? drag : nil
        receives = keep ? receives : [:]
        reportTarget?(drag?.lastUpdate != nil)
    }

    var reportTarget: (@MainActor (Bool) -> Void)?
    var admit: (@MainActor () -> (@MainActor (any Error) -> Void)?)?
    var importFiles: (@MainActor ([URL]) -> Bool)?

    private var receives: [UUID: (work: Task<Void, Never>, failure: (@MainActor (any Error) -> Void)?)] = [:]

    // --- [REGISTRATION]

    func registerForFileAndPromiseDrops() { registerForDraggedTypes([.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map(NSPasteboard.PasteboardType.init(rawValue:))) }

    func detach() {
        configure(policy: policy, isEnabled: false)
        (reportTarget, admit, importFiles) = (nil, nil, nil)
        unregisterDraggedTypes()
    }

    // --- [DRAGGING]

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        clearTarget()
        return draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let indices = admittedIndices(in: sender)
        let target = indices.isEmpty ? nil : sender
        let now = ProcessInfo.processInfo.systemUptime
        target?.numberOfValidItemsForDrop = indices.count
        enclosingScrollView?.scroll(atDragEdge: target?.draggingLocation, elapsed: now - (drag?.lastUpdate ?? now), rate: policy.edgeScrollRate)
        drag?.lastUpdate = target.map { _ in now }
        reportTarget?(target != nil)
        return target == nil ? [] : .copy
    }

    override func draggingExited(_: (any NSDraggingInfo)?) { clearTarget() }
    override func draggingEnded(_: any NSDraggingInfo) { clearTarget() }

    override func wantsPeriodicDraggingUpdates() -> Bool { drag?.lastUpdate != nil && policy.edgeScrollRate.positiveFinite != nil && enclosingScrollView != nil }

    override func updateDraggingItemsForDrag(_ sender: (any NSDraggingInfo)?) {
        let indices = sender.map(admittedIndices) ?? []
        unsafe sender?.enumerateDraggingItems(options: [], for: self, classes: [NSFilePromiseReceiver.self, NSURL.self, NSPasteboardItem.self], searchOptions: [:]) { item, index, _ in
            let provider = self.drag?.hiddenPreviews[index] ?? item.imageComponentsProvider
            let visible = indices.isEmpty || indices.contains(index)
            self.drag?.hiddenPreviews[index] = visible ? nil : provider
            item.imageComponentsProvider = visible ? provider : nil
        }
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { clearTarget() }
        let live = acceptsCopy(from: sender) ? candidates(in: sender).filter { $0.candidate.file.map { file in [file].withSecurityScope { !policy.accepted([file]).isEmpty } } != false } : []
        let chosen = policy.allowsMultiple ? live : Array(live.prefix(1))
        let fail = chosen.isEmpty ? nil : admit?()
        let (files, promises) = (chosen.compactMap(\.candidate.file), chosen.compactMap(\.candidate.promise))
        let isScheduled = !promises.isEmpty && policy.scopedDestination.withSecurityScope { receive(promises, reporting: fail) }
        return !files.isEmpty && files.withSecurityScope { importFiles?(files) == true } || isScheduled
    }

    private func receive(_ receivers: [NSFilePromiseReceiver], reporting fail: (@MainActor (any Error) -> Void)?) -> Bool {
        let (policy, id, queue) = (policy, UUID(), OperationQueue())
        let destination = policy.promiseDestination ?? FileManager.default.temporaryDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
        let temporary = policy.promiseDestination == nil ? destination : nil
        let (stream, feed) = AsyncStream<(source: Int, file: Result<URL, any Error>)>.makeStream()
        do { try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true) } catch {
            fail?(error)
            return false
        }
        queue.isSuspended = true
        let names = receivers.enumerated().map { source, receiver in
            receiver.receivePromisedFiles(atDestination: destination, options: [:], operationQueue: queue) { @Sendable url, error in feed.yield((source, error.map(Result.failure) ?? .success(url))) }
            return receiver.fileNames
        }
        let expected = names.joined().count
        let work = Task.immediate { @MainActor [weak self] in
            await policy.scopedDestination.withSecurityScope { () async -> Void in
                let replies = await Array(stream.prefix(expected))
                feed.finish()
                let received = replies.enumerated().compactMap { arrival, reply in
                    reply.file.success.map { url in (order: (reply.source, names[reply.source].firstIndex(of: url.lastPathComponent) ?? .max, arrival), url: url) }
                }
                let claimed = await policy.claimable(received.sorted { first, second in first.order < second.order }.map(\.url))
                let isImported = self?.receives[id] != nil && !claimed.isEmpty && self?.importFiles?(claimed) == true
                let failures = await temporary?.discardChildren(keeping: isImported ? claimed : []) ?? []
                let errors = replies.compactMap(\.file.failure) + failures
                errors.forEach { self?.receives[id]?.failure?($0) }
                self?.receives[id] = nil
            }
        }
        receives[id] = expected > 0 ? (work, fail) : nil
        queue.isSuspended = false
        return expected > 0
    }

    private func clearTarget() {
        drag = nil
        reportTarget?(false)
    }

    // --- [CANDIDATES]

    private func acceptsCopy(from sender: any NSDraggingInfo) -> Bool { isDropEnabled && importFiles != nil && sender.draggingSourceOperationMask.contains(.copy) }

    private func admittedIndices(in sender: any NSDraggingInfo) -> IndexSet {
        let sequence = sender.draggingSequenceNumber
        drag = drag?.sequence == sequence ? drag : Drag(sequence: sequence, indices: IndexSet(candidates(in: sender).map(\.index).prefix(policy.allowsMultiple ? .max : 1)))
        return acceptsCopy(from: sender) ? drag?.indices ?? [] : []
    }

    private func candidates(in sender: any NSDraggingInfo) -> [(index: Int, candidate: Candidate)] {
        var candidates: [(index: Int, candidate: Candidate)] = []
        unsafe sender.enumerateDraggingItems(
            options: [], for: self, classes: [NSFilePromiseReceiver.self, NSURL.self],
            searchOptions: [.urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: policy.selectableTypes.map(\.identifier)]
        ) { item, index, _ in
            let candidate = (item.item as? NSFilePromiseReceiver).map { self.policy.acceptsPromise($0) ? Candidate.promise($0) : nil } ?? (item.item as? URL).map(Candidate.file)
            candidates += candidate.map { [(index, $0)] } ?? []
        }
        return candidates.sorted { left, right in left.index < right.index }
    }
}

struct FilePromiseDropModifier: ViewModifier {
    let policy: FileDropPolicy
    var isEnabled = true
    var isTargeted: Binding<Bool>?
    let admit: @MainActor () -> (@MainActor (any Error) -> Void)?
    let onDrop: @MainActor ([URL]) -> Bool

    @Environment(\.isEnabled) private var environmentEnabled

    func body(content: Content) -> some View {
        content.background {
            FilePromiseDropRepresentable(policy: policy, isEnabled: isEnabled && environmentEnabled, reportTarget: { isTargeted?.commit($0) }, admit: admit, importFiles: onDrop).accessibilityHidden(
                true)
        }.onDisappear { isTargeted?.commit(false) }
    }
}

private struct FilePromiseDropRepresentable: NSViewRepresentable {
    let policy: FileDropPolicy
    let isEnabled: Bool
    let reportTarget: @MainActor (Bool) -> Void
    let admit: @MainActor () -> (@MainActor (any Error) -> Void)?
    let importFiles: @MainActor ([URL]) -> Bool

    func makeNSView(context _: Context) -> FilePromiseDropReceiver {
        let receiver = FilePromiseDropReceiver()
        receiver.registerForFileAndPromiseDrops()
        return receiver
    }

    func updateNSView(_ receiver: FilePromiseDropReceiver, context _: Context) {
        (receiver.reportTarget, receiver.admit, receiver.importFiles) = (reportTarget, admit, importFiles)
        receiver.configure(policy: policy, isEnabled: isEnabled)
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

extension URL {
    func currentContentType() -> UTType? {
        var url = self
        url.removeCachedResourceValue(forKey: .contentTypeKey)
        return isFileURL ? Result(catching: { try url.resourceValues(forKeys: [.contentTypeKey]) }).success?.contentType : nil
    }

    @concurrent fileprivate func discardChildren(keeping kept: [URL]) async -> [any Error] {
        let names = Set(kept.map(\.lastPathComponent))
        let children = Result { kept.isEmpty ? [] : try FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: nil) }
        let unclaimed = kept.isEmpty ? [self] : (children.success ?? []).filter { !names.contains($0.lastPathComponent) }
        return [children.failure].compactMap(\.self) + unclaimed.compactMap { url in Result { try FileManager.default.removeItem(at: url) }.failure }
    }
}

extension NSScrollView {
    fileprivate func scroll(atDragEdge windowLocation: CGPoint?, elapsed: TimeInterval, rate: CGFloat) {
        let clip = contentView
        let visible = clip.bounds
        let point = windowLocation.map { clip.convert($0, from: nil) } ?? visible.origin
        func origin(_ point: CGFloat, from start: CGFloat, over length: CGFloat, line: CGFloat) -> CGFloat {
            let band = min(line.positiveFinite ?? 1, length / 2)
            let (before, after) = (min(max(1 - (point - start) / band, 0), 1), min(max(1 - (start + length - point) / band, 0), 1))
            return start + (after * after - before * before) * min(band, rate * length * elapsed)
        }
        let isNear = visible.insetBy(dx: -horizontalLineScroll, dy: -verticalLineScroll).contains(point)
        let canScroll = windowLocation != nil && isNear && visible.size.isPositiveFinite && rate.positiveFinite != nil && elapsed > 0
        let moved =
            canScroll
            ? CGPoint(x: origin(point.x, from: visible.minX, over: visible.width, line: horizontalLineScroll), y: origin(point.y, from: visible.minY, over: visible.height, line: verticalLineScroll))
            : visible.origin
        let next = clip.constrainBoundsRect(CGRect(origin: moved, size: visible.size)).origin
        switch next {
        case _ where canScroll && next != visible.origin:
            clip.scroll(to: next)
            reflectScrolledClipView(clip)
        default: return
        }
    }
}

extension View {
    public func fileDropTarget(
        policy: FileDropPolicy = .init(), isEnabled: Bool = true, isTargeted: Binding<Bool>? = nil, onFailure: (@MainActor (any Error) -> Void)? = nil, onDrop: @escaping @MainActor ([URL]) -> Bool
    ) -> some View { modifier(FilePromiseDropModifier(policy: policy, isEnabled: isEnabled, isTargeted: isTargeted, admit: { onFailure }, onDrop: onDrop)) }
}
