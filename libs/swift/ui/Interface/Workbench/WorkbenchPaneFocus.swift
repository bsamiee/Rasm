internal import AppKit
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class WorkbenchPaneFocus<Pane: Hashable & Sendable> {
    private final class Responder {
        weak var view: NSView?

        init(_ view: NSView) { self.view = view }
    }

    var onChange: (@MainActor (Pane) -> Void)?
    private(set) weak var window: NSWindow?
    private(set) var requested: Pane?
    private let roots: @MainActor () -> [Pane: NSView]
    private let isSettled: @MainActor () -> Bool
    private var pending: Pane?
    private var reported: Pane?
    private var remembered: [Pane: Responder] = [:]
    private var responderObservation: NSKeyValueObservation?
    private var task: Task<Void, any Error>?

    init(roots: @escaping @MainActor () -> [Pane: NSView], whenSettled isSettled: @escaping @MainActor () -> Bool) { (self.roots, self.isSettled) = (roots, isSettled) }

    isolated deinit { task?.cancel() }

    // --- [REQUESTS]

    func attach(to window: NSWindow?) {
        self.window = window
        responderObservation = window?.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.schedule() } }
        schedule()
    }

    func detach() {
        task.take()?.cancel()
        (window, responderObservation, onChange, pending) = (nil, nil, nil, nil)
    }

    func request(_ pane: Pane?) {
        (requested, pending) = (pane, pane)
        schedule()
    }

    func retain(_ panes: Set<Pane>, visible: [Pane], keepsHierarchy: Bool) {
        pending = (pending ?? (keepsHierarchy ? nil : focused(in: roots()))).flatMap { pane in visible.contains(pane) ? pane : nil }
        remembered = remembered.filter { pane, _ in panes.contains(pane) }
    }

    func layoutChanged() {
        switch pending {
        case .some: schedule()
        case nil: ()
        }
    }

    func schedule() {
        task =
            task
            ?? window.map { _ in
                Task { @MainActor [weak self] in
                    try Task.checkCancellation()
                    self?.reconcile()
                }
            }
    }

    // --- [RESOLUTION]

    private func reconcile() {
        task = nil
        let roots = roots()
        let held = focused(in: roots)
        let target = pending.flatMap { pane in roots[pane].map { (pane: pane, root: $0) } }
        switch (window, target) {
        case (let window?, let target?) where isSettled() && accepts(target.root, in: window):
            pending = held == target.pane || restore(target.pane, in: target.root, of: window) || focused(in: roots) != nil ? nil : target.pane
        case (_, _): ()
        }
        let focused = focused(in: roots)
        (focused ?? requested).flatMap { roots[$0] }.map(Self.tabSlots)?.forEach { slot in slot.scheduleFocus() }
        switch focused {
        case let pane? where window?.isKeyWindow == true && window?.attachedSheet == nil && pending == nil && (pane != reported || pane != requested):
            reported = pane
            onChange?(pane)
        case .some, nil: ()
        }
    }

    private func accepts(_ root: NSView, in window: NSWindow) -> Bool {
        window.isKeyWindow && window.attachedSheet == nil && (unsafe root.window) === window && !root.isHiddenOrHasHiddenAncestor && !root.bounds.isEmpty
    }

    private func restore(_ pane: Pane, in root: NSView, of window: NSWindow) -> Bool {
        FocusTrap.restoreResponder(remembered[pane]?.view, inside: root, in: window) || Self.tabSlots(in: root).contains { slot in slot.focusContent(in: window) }
            || FocusTrap.focusInitialTarget(inside: root, in: window) || (root.acceptsFirstResponder && FocusTrap.focus(root, in: window))
    }

    private func focused(in roots: [Pane: NSView]) -> Pane? {
        FocusRestoreStack.unwrapResponder(window?.firstResponder).flatMap { responder in
            let pane = roots.first { _, root in responder === root || responder.isDescendant(of: root) }?.key
            remembered.merge(pane.map { [$0: Responder(responder)] } ?? [:]) { held, next in held.view === next.view ? held : next }
            return pane
        }
    }

    private static func tabSlots(in root: NSView) -> [WorkbenchTabSlotView] {
        sequence(state: [root]) { pending -> NSView? in
            pending.popLast().map { view in
                pending.append(contentsOf: view is WorkbenchTabSlotView ? [] : view.subviews.reversed())
                return view
            }
        }.compactMap { $0 as? WorkbenchTabSlotView }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FocusTrap {
    static func restoreResponder(_ responder: NSView?, inside root: NSView, in window: NSWindow) -> Bool {
        responder.map { view in
            (view === root || view.isDescendant(of: root)) && FocusRestoreStack.canRestore(view, in: window) && window.makeFirstResponder(view)
                && containsResponder(window.firstResponder, inside: root)
        } ?? false
    }
}
