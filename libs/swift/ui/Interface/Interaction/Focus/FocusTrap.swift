internal import Algorithms
public import AppKit
public import Foundation
internal import IdentifiedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public final class FocusRestoreStack {
    private struct WeakEntry: Identifiable {
        let id: UUID
        weak var view: NSView?
        weak var window: NSWindow?
        weak var root: NSView?
    }

    private var entries: IdentifiedArrayOf<WeakEntry> = []

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    // --- [RESPONDERS]

    public static func unwrapResponder(_ responder: NSResponder?) -> NSView? {
        switch responder {
        case let editor as NSTextView where editor.isFieldEditor:
            switch editor.delegate {
            case let control as NSControl where control.currentEditor() === editor: control
            case is NSControl: editor
            case let owner as NSView where unsafe owner.window === editor.window: owner
            default: editor
            }
        case let view as NSView: view
        default: nil
        }
    }

    public static func canRestore(_ view: NSView, in window: NSWindow, requireKeyWindow: Bool = true) -> Bool {
        (unsafe view.window === window) && window.isVisible && (!requireKeyWindow || window.isKeyWindow) && FocusTrap.accepts(view)
            && FocusModalityTracker.attached(to: window)?.activeTrap(in: window).map { FocusTrap.containsResponder(view, inside: $0) } != false
    }

    // --- [ENTRIES]

    @discardableResult public func push(from window: NSWindow?, id: UUID = UUID()) -> UUID { push(view: Self.unwrapResponder(window?.firstResponder), in: window, id: id) }

    @discardableResult public func push(view: NSView?, in window: NSWindow?, id: UUID = UUID()) -> UUID { push(view: view, in: window, root: nil, id: id) }

    fileprivate func push(view: NSView?, in window: NSWindow?, root: NSView?, id: UUID = UUID()) -> UUID {
        entries.remove(id: id)
        entries.append(WeakEntry(id: id, view: view, window: window, root: root))
        return id
    }

    @discardableResult public func popAndRestore(id: UUID? = nil, requireKeyWindow: Bool = true) -> Bool { pop(id: id, restoresFocus: true, requireKeyWindow: requireKeyWindow) }

    fileprivate func pop(id: UUID?, restoresFocus: Bool, requireKeyWindow: Bool) -> Bool {
        let removed = (id ?? entries.ids.last).flatMap(entries.index(id:)).map { (index: $0, entry: entries.remove(at: $0)) }
        return removed.map { index, entry in
            let target = restoresFocus ? entry.view : nil
            let later = entries.indices.dropFirst(index).filter { entries[$0].window === entry.window }
            let heir = later.first { successor in entry.root.map { FocusTrap.containsResponder(entries[successor].view, inside: $0) } == true }
            heir.map { entries[$0].view = target }
            return later.isEmpty && entry.window.map { window in target.map { Self.canRestore($0, in: window, requireKeyWindow: requireKeyWindow) && FocusTrap.focus($0, in: window) } == true } == true
        } ?? false
    }

    public func pruneInvalid() { entries.removeAll { entry in entry.window == nil } }
    public func clear() { entries.removeAll() }
    fileprivate func removeEntries(in window: NSWindow) { entries.removeAll { entry in entry.window === window } }
}

private struct FocusTrapModifier: ViewModifier {
    let isActive: Bool
    let restoresFocus: Bool
    let externalStack: FocusRestoreStack?
    let allowsRestoration: @MainActor () -> Bool

    @Namespace private var trapScope

    func body(content: Content) -> some View {
        FocusTrapRepresentable(content: content.focusScope(trapScope), isActive: isActive, restoresFocus: restoresFocus, restoreStack: externalStack, allowsRestoration: allowsRestoration)
    }
}

private struct FocusTrapRepresentable<Root: View>: NSViewRepresentable {
    final class Host: NSHostingView<HostedContent<Root>> {
        private struct Activation {
            enum InitialFocus { case pending, attempting, settled }

            let input: FocusModalityTracker
            let stack: FocusRestoreStack?
            let observation: WindowObservation
            let restoreID: UUID?
            var initialFocus: InitialFocus = .pending
        }

        private var requestedActive = false
        private var restoresFocus = false
        private weak var stack: FocusRestoreStack?
        private var allowsRestoration: @MainActor () -> Bool = { true }
        private var activation: Activation?

        isolated deinit { deactivate() }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            reconcile(in: newWindow === (unsafe window) ? newWindow : nil)
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reconcile(in: unsafe window)
        }

        override func layout() {
            super.layout()
            focusWhenReady()
        }

        func configure(isActive: Bool, restoresFocus: Bool, restoreStack: FocusRestoreStack?, allowsRestoration: @escaping @MainActor () -> Bool) {
            reconcile(in: stack === restoreStack && self.restoresFocus == restoresFocus ? (unsafe window) : nil)
            (self.allowsRestoration, self.restoresFocus, stack, requestedActive) = (allowsRestoration, restoresFocus, restoreStack, isActive)
            reconcile(in: unsafe window)
        }

        func deactivate() {
            let ending = activation.take()
            ending?.input.removeTrap(self)
            ending?.restoreID.map { _ = ending?.stack?.pop(id: $0, restoresFocus: allowsRestoration(), requireKeyWindow: false) }
        }

        private func focusWhenReady() {
            let ready = (unsafe window).flatMap { window in
                window.isKeyWindow && !window.isBlockedByModalInput && activation?.initialFocus == .pending && activation?.input.activeTrap(in: window) === self ? window : nil
            }
            ready.map { window in
                activation?.initialFocus = .attempting
                let isFocused = FocusTrap.focusInitialTarget(inside: self, in: window) || FocusTrap.hasFocusedTarget(inside: self, in: window)
                activation?.initialFocus = isFocused ? .settled : .pending
            }
        }

        private func reconcile(in window: NSWindow?) {
            let target = requestedActive ? window : nil
            activation = activation ?? target.map(activate)
            (target == nil ? deactivate : nil)?()
        }

        private func activate(in window: NSWindow) -> Activation {
            let input = FocusModalityTracker.for(window)
            let stack = restoresFocus ? stack ?? input.restoreStack : nil
            let restoreID = stack?.push(view: FocusRestoreStack.unwrapResponder(window.firstResponder), in: window, root: self)
            input.addTrap(self)
            needsLayout = true
            return Activation(input: input, stack: stack, observation: WindowObservation(for: window) { [weak self] event, _ in self?.receive(event) }, restoreID: restoreID)
        }

        private func receive(_ event: WindowEvent) {
            let isClosing = event == .willClose
            (isClosing ? (unsafe window) : nil).map { activation?.stack?.removeEntries(in: $0) }
            let initialFocus = isClosing ? .pending : activation?.initialFocus ?? .pending
            activation?.initialFocus = initialFocus
            (event == .becameKey || event == .didEndSheet ? focusWhenReady : nil)?()
        }
    }

    let content: Root
    let isActive: Bool
    let restoresFocus: Bool
    let restoreStack: FocusRestoreStack?
    let allowsRestoration: @MainActor () -> Bool

    func makeNSView(context: Context) -> Host { Host(rootView: HostedContent(content, environment: context.environment)) }

    func updateNSView(_ view: Host, context: Context) {
        view.update(content, environment: context.environment, transaction: context.transaction)
        view.configure(isActive: isActive, restoresFocus: restoresFocus, restoreStack: restoreStack, allowsRestoration: allowsRestoration)
    }

    static func dismantleNSView(_ view: Host, coordinator _: Void) { view.deactivate() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor public enum FocusTrap {
    public nonisolated static func nextTarget<ID: Equatable>(in candidates: [ID], current: ID?, backward: Bool) -> ID? {
        RovingFocus.step(in: candidates, current: current, offset: backward ? -1 : 1, boundary: .wrap)
    }

    public static func containsResponder(_ responder: NSResponder?, inside root: NSView) -> Bool {
        FocusRestoreStack.unwrapResponder(responder).map { view in view === root || view.isDescendant(of: root) } ?? false
    }

    static func inputWindow(for root: NSView) -> NSWindow? {
        (unsafe root.window).flatMap { window in
            let ready = window.isKeyWindow && !window.isBlockedByModalInput && !root.isHiddenOrHasHiddenAncestor && !root.bounds.isEmpty
            return ready && FocusModalityTracker.attached(to: window)?.activeTrap(in: window).map { containsResponder(root, inside: $0) } != false ? window : nil
        }
    }

    static func restoreResponder(_ responder: NSView?, inside root: NSView, in window: NSWindow) -> Bool {
        responder.map { view in
            (view === root || view.isDescendant(of: root)) && FocusRestoreStack.canRestore(view, in: window) && window.makeFirstResponder(view)
                && containsResponder(window.firstResponder, inside: root)
        } ?? false
    }

    static func views(in root: NSView, stoppingAt boundary: @escaping @MainActor (NSView) -> Bool = { _ in false }) -> some Sequence<NSView> {
        sequence(state: [root]) { views -> NSView? in
            views.popLast().map { view in
                views.append(contentsOf: (boundary(view) ? [] : view.subviews).reversed())
                return view
            }
        }
    }

    public static func keyViews(inside root: NSView) -> [NSView] { views(in: root).dropFirst().filter(isEligibleKeyView) }

    public static func isEligibleKeyView(_ view: NSView) -> Bool { view.canBecomeKeyView && accepts(view) && !view.visibleRect.isEmpty }

    public static func focusInitialTarget(inside root: NSView, in window: NSWindow) -> Bool { !hasFocusedTarget(inside: root, in: window) && step(inside: root, in: window, backward: false) }

    @discardableResult public static func step(inside root: NSView, in window: NSWindow, backward: Bool) -> Bool {
        let current = FocusRestoreStack.unwrapResponder(window.firstResponder)
        let anchor = current ?? window.initialFirstResponder
        let native = sequence(state: (next: anchor, visited: Set<ObjectIdentifier>())) { state -> NSView? in
            switch state.next {
            case let view? where state.visited.insert(ObjectIdentifier(view)).inserted:
                state.next = backward ? (unsafe view.previousValidKeyView) : (unsafe view.nextValidKeyView)
                return view
            default: return nil
            }
        }.lazy.filter { view in view !== current && view !== root && view.isDescendant(of: root) && isEligibleKeyView(view) }
        return native.contains { focus($0, in: window) }
            || {
                let candidates = keyViews(inside: root)
                let ordered = backward ? Array(candidates.reversed()) : candidates
                let start = current.flatMap { responder in ordered.firstIndex { $0 === responder } }.map { $0 + 1 } ?? 0
                return chain(ordered.dropFirst(start), ordered.prefix(start)).contains { focus($0, in: window) }
            }()
    }

    @discardableResult static func focus(_ view: NSView, in window: NSWindow) -> Bool { window.makeFirstResponder(view) && containsResponder(window.firstResponder, inside: view) }

    fileprivate static func accepts(_ view: NSView) -> Bool { view.acceptsFirstResponder && (view as? NSControl)?.isEnabled != false && !view.isHiddenOrHasHiddenAncestor }

    fileprivate static func hasFocusedTarget(inside root: NSView, in window: NSWindow) -> Bool {
        FocusRestoreStack.unwrapResponder(window.firstResponder).map { view in view !== root && view.isDescendant(of: root) } ?? false
    }
}

extension View {
    public func focusTrap(isActive: Bool = true, restoresFocus: Bool = true, restoreStack: FocusRestoreStack? = nil) -> some View {
        modifier(FocusTrapModifier(isActive: isActive, restoresFocus: restoresFocus, externalStack: restoreStack, allowsRestoration: { true }))
    }

    func focusTrap(isActive: Bool, restoreStack: FocusRestoreStack, allowsRestoration: @escaping @MainActor () -> Bool) -> some View {
        modifier(FocusTrapModifier(isActive: isActive, restoresFocus: true, externalStack: restoreStack, allowsRestoration: allowsRestoration))
    }
}
