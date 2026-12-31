internal import AppKit
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class WorkbenchTabMount {
    let view: NSHostingView<HostedContent<Subview>>
    fileprivate weak var responder: NSView?
    fileprivate weak var slot: WorkbenchTabSlotView?

    init(_ content: HostedContent<Subview>) {
        view = NSHostingView(rootView: content)
        view.sizingOptions = []
        view.autoresizingMask = [.width, .height]
    }

    fileprivate func bridge(_ options: NSHostingSceneBridgingOptions) {
        switch options {
        case view.sceneBridgingOptions: ()
        default: view.sceneBridgingOptions = options
        }
    }
}

@MainActor final class WorkbenchTabMounts<ID: Hashable & Sendable, Document: Hashable> {
    private struct Entry {
        let document: Document
        let mount: WorkbenchTabMount
    }

    var centers: [ID: CGFloat] = [:]
    private(set) var preferredFocus: ID?
    private var hosts: OrderedDictionary<ID, Entry> = [:]
    private var visible: Set<ID> = []
    private var detachedLimit = 0

    // --- [HOSTS]

    fileprivate func host(_ slot: WorkbenchTabSlot<ID, Document>, environment: EnvironmentValues, transaction: Transaction) -> WorkbenchTabMount {
        switch hosts[slot.id] {
        case let entry? where entry.document == slot.document:
            hosts.removeValue(forKey: slot.id)
            hosts[slot.id] = entry
            entry.mount.view.update(slot.content, environment: environment, transaction: transaction)
            return entry.mount
        case let replaced:
            replaced?.mount.slot?.detach()
            hosts.removeValue(forKey: slot.id)
            let mount = WorkbenchTabMount(HostedContent(slot.content, environment: environment))
            hosts[slot.id] = Entry(document: slot.document, mount: mount)
            prune(keeping: slot.id)
            return mount
        }
    }

    fileprivate func bridge(_ options: NSHostingSceneBridgingOptions, to active: WorkbenchTabMount) { hosts.values.forEach { entry in entry.mount.bridge(entry.mount === active ? options : []) } }

    fileprivate func limitDetached(to count: Int) {
        detachedLimit = max(0, count)
        prune()
    }

    func show(_ ids: Set<ID>) {
        visible = ids
        prune()
    }

    fileprivate func prune(keeping pinned: ID? = nil) {
        let detached = hosts.elements.filter { id, entry in entry.mount.slot == nil && !visible.contains(id) && id != pinned }.map(\.key)
        detached.dropLast(detachedLimit).forEach { id in hosts.removeValue(forKey: id) }
    }

    func retain(_ documents: [ID: Document]) {
        let retired = hosts.elements.filter { id, entry in documents[id] != entry.document }
        retired.forEach { id, entry in
            entry.mount.slot?.detach()
            hosts.removeValue(forKey: id)
        }
        centers = centers.filter { documents[$0.key] != nil }
        preferredFocus = preferredFocus.flatMap { documents[$0] == nil ? nil : $0 }
    }

    // --- [FOCUS]

    func requestFocus(_ id: ID?, alreadySelected: Bool = false) {
        preferredFocus = id ?? preferredFocus
        switch id.flatMap({ id in hosts[id]?.mount.slot.map { (id: id, slot: $0) } }) {
        case let shown? where alreadySelected: shown.slot.requestFocus { [weak self] in self?.resolveFocus(shown.id) }
        case .some, nil: ()
        }
    }

    func resolveFocus(_ id: ID) { preferredFocus = preferredFocus == id ? nil : preferredFocus }
}

final class WorkbenchTabSlotView: NSView {
    fileprivate var onDetach: (@MainActor () -> Void)?
    private var host: WorkbenchTabMount?
    private var inheritsFocus = false
    private var focusTask: Task<Void, any Error>?
    private var onFocus: (@MainActor () -> Void)?

    isolated deinit { focusTask?.cancel() }

    fileprivate func mount(_ next: WorkbenchTabMount, onFocus: (@MainActor () -> Void)?) {
        switch host {
        case let held? where held === next: ()
        case .some, nil: replaceHost(with: next)
        }
        requestFocus(onFocus)
    }

    fileprivate func requestFocus(_ onFocus: (@MainActor () -> Void)?) {
        self.onFocus = onFocus
        scheduleFocus()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleFocus()
    }

    override func layout() {
        super.layout()
        scheduleFocus()
    }

    func scheduleFocus() { focusTask = focusTask ?? (inheritsFocus || onFocus != nil ? resolving() : nil) }

    func focusContent(in window: NSWindow) -> Bool {
        host.map { mount in
            FocusTrap.containsResponder(window.firstResponder, inside: mount.view) || FocusTrap.restoreResponder(mount.responder, inside: mount.view, in: window)
                || FocusTrap.focusInitialTarget(inside: mount.view, in: window)
        } ?? false
    }

    fileprivate func detach() {
        let detached = host.take()
        focusTask.take()?.cancel()
        (inheritsFocus, onFocus) = (false, nil)
        switch (detached, FocusRestoreStack.unwrapResponder((unsafe window)?.firstResponder)) {
        case (let mount?, let view?) where view === mount.view || view.isDescendant(of: mount.view): mount.responder = view
        case (_, _): ()
        }
        detached?.slot = nil
        detached?.bridge([])
        detached?.view.removeFromSuperview()
        onDetach?()
    }

    private func replaceHost(with next: WorkbenchTabMount) {
        let hadFocus = FocusTrap.containsResponder((unsafe window)?.firstResponder, inside: self)
        detach()
        next.slot?.detach()
        inheritsFocus = hadFocus
        next.view.frame = bounds
        addSubview(next.view)
        host = next
        next.slot = self
    }

    private func resolving() -> Task<Void, any Error> {
        Task { @MainActor [weak self] in
            try Task.checkCancellation()
            self?.resolveFocus()
        }
    }

    private func resolveFocus() {
        focusTask = nil
        switch unsafe window {
        case let window? where window.isKeyWindow && window.attachedSheet == nil && !isHiddenOrHasHiddenAncestor && !bounds.isEmpty && focusContent(in: window):
            inheritsFocus = false
            onFocus.take()?()
        case .some, nil: ()
        }
    }
}

struct WorkbenchTabSlot<ID: Hashable & Sendable, Document: Hashable>: NSViewRepresentable {
    let id: ID
    let document: Document
    let content: Subview
    let mounts: WorkbenchTabMounts<ID, Document>
    let activates: Bool

    func makeNSView(context _: Context) -> WorkbenchTabSlotView { WorkbenchTabSlotView() }

    func updateNSView(_ view: WorkbenchTabSlotView, context: Context) {
        let options = context.environment.workbenchSceneBridging
        var environment = context.environment
        environment.workbenchSceneBridging = []
        mounts.limitDetached(to: environment.workbenchRetainedTabs)
        view.onDetach = { [weak mounts] in mounts?.prune() }
        let host = mounts.host(self, environment: environment, transaction: context.transaction)
        let onFocus: @MainActor () -> Void = { [weak mounts] in mounts?.resolveFocus(id) }
        view.mount(host, onFocus: activates && mounts.preferredFocus == id ? onFocus : nil)
        activates ? mounts.bridge(options, to: host) : host.bridge([])
    }

    static func dismantleNSView(_ view: WorkbenchTabSlotView, coordinator _: Void) { view.detach() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var workbenchRetainedTabs = 6 }

extension View { public func workbenchRetainedTabs(_ count: Int) -> some View { environment(\.workbenchRetainedTabs, count) } }
