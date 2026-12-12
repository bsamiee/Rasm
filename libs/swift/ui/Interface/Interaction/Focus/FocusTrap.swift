public import AppKit
public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct FocusRestoreHistory<Target: Equatable & Sendable>: Equatable, Sendable {
    // --- [ENTRIES]

    public struct Entry: Equatable, Sendable {
        public let id: UUID
        public let target: Target?

        public init(target: Target?, id: UUID = UUID()) {
            self.id = id
            self.target = target
        }
    }

    public private(set) var entries: [Entry] = []

    public init(entries: [Entry] = []) { self.entries = entries }

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }
    public var topTarget: Target? { entries.last?.target }

    // --- [TRANSITIONS]

    @discardableResult public mutating func push(_ target: Target?, id: UUID = UUID()) -> UUID {
        entries.removeAll { entry in entry.id == id }
        entries.append(Entry(target: target, id: id))
        return id
    }

    public mutating func pop(id: UUID? = nil) -> (restoredTop: Bool, target: Target?) {
        let index =
            switch id {
            case let id?: entries.lastIndex { entry in entry.id == id }
            case nil: entries.indices.last
            }
        return index.map { index in
            let entry = entries.remove(at: index)
            let isTop = index == entries.endIndex
            return (isTop, isTop ? entry.target : nil)
        } ?? (false, nil)
    }

    public mutating func removeAll(where shouldRemove: (Entry) -> Bool) { entries.removeAll(where: shouldRemove) }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor public final class FocusRestoreStack {
    // --- [TYPES]

    private struct WeakEntry {
        let id: UUID
        weak var view: NSView?
        weak var window: NSWindow?
        weak var root: NSView?
    }

    // --- [STATE]

    private var entries: [WeakEntry] = []

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    // --- [RESPONDER_RESOLUTION]

    public static func unwrapResponder(_ responder: NSResponder?) -> NSView? {
        switch responder {
        case let editor as NSTextView where editor.isFieldEditor: editor.delegate as? NSView
        case let view as NSView: view
        default: nil
        }
    }

    public static func canRestore(_ view: NSView, in window: NSWindow, requireKeyWindow: Bool = true) -> Bool {
        (unsafe view.window === window) && window.isVisible && (!requireKeyWindow || window.isKeyWindow) && view.acceptsFirstResponder && !view.isHiddenOrHasHiddenAncestor
    }

    // --- [STACK]

    @discardableResult public func push(from window: NSWindow?, id: UUID = UUID()) -> UUID { push(view: Self.unwrapResponder(window?.firstResponder), in: window, id: id) }

    @discardableResult public func push(view: NSView?, in window: NSWindow?, id: UUID = UUID()) -> UUID { push(view: view, in: window, root: nil, id: id) }

    fileprivate func push(view: NSView?, in window: NSWindow?, root: NSView?, id: UUID = UUID()) -> UUID {
        entries.removeAll { entry in entry.id == id }
        entries.append(WeakEntry(id: id, view: view, window: window, root: root))
        return id
    }

    @discardableResult public func popAndRestore(id: UUID? = nil, requireKeyWindow: Bool = true) -> Bool {
        let index =
            switch id {
            case let id?: entries.lastIndex { entry in entry.id == id }
            case nil: entries.indices.last
            }
        return index.map { index in
            let removed = entries.remove(at: index)
            switch (entries.indices.contains(index), removed.root) {
            case (true, let root?) where FocusTrap.containsResponder(entries[index].view, inside: root):
                let successor = entries[index]
                entries[index] = WeakEntry(id: successor.id, view: removed.view, window: removed.window, root: successor.root)
                return false
            case (true, _): return false
            case (false, _):
                return switch (removed.window, removed.view) {
                case let (window?, view?) where Self.canRestore(view, in: window, requireKeyWindow: requireKeyWindow): window.makeFirstResponder(view)
                default: false
                }
            }
        } ?? false
    }

    public func pruneInvalid() { entries.removeAll { entry in entry.window == nil } }

    public func clear() { entries.removeAll() }

    fileprivate func removeEntries(in window: NSWindow) { entries.removeAll { entry in entry.window === window } }
}

@MainActor public enum FocusTrap {
    // --- [TRAVERSAL]

    public nonisolated static func nextTarget<ID: Equatable>(in candidates: [ID], current: ID?, backward: Bool) -> ID? {
        RovingFocus.step(in: candidates, current: current, offset: backward ? -1 : 1, boundary: .wrap)
    }

    public static func containsResponder(_ responder: NSResponder?, inside root: NSView) -> Bool {
        FocusRestoreStack.unwrapResponder(responder).map { view in view === root || view.isDescendant(of: root) } ?? false
    }

    public static func keyViews(inside root: NSView) -> [NSView] {
        root.subviews.flatMap { view in
            let descendantTargets = keyViews(inside: view)
            return isEligibleKeyView(view) ? [view] + descendantTargets : descendantTargets
        }
    }

    public static func isEligibleKeyView(_ view: NSView) -> Bool { view.canBecomeKeyView && view.acceptsFirstResponder && !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty }

    public static func focusInitialTarget(inside root: NSView, in window: NSWindow) -> Bool {
        switch FocusRestoreStack.unwrapResponder(window.firstResponder) {
        case let focused? where focused !== root && focused.isDescendant(of: root): false
        default: step(inside: root, in: window, backward: false)
        }
    }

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
        return native.contains(where: window.makeFirstResponder) || (nextTarget(in: keyViews(inside: root), current: current, backward: backward).map(window.makeFirstResponder) ?? false)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func focusTrap(isActive: Bool = true, restoresFocus: Bool = true, restoreStack: FocusRestoreStack? = nil) -> some View {
        modifier(FocusTrapModifier(isActive: isActive, restoresFocus: restoresFocus, externalStack: restoreStack))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct FocusTrapModifier: ViewModifier {
    let isActive: Bool
    let restoresFocus: Bool
    let externalStack: FocusRestoreStack?

    @State private var localStack = FocusRestoreStack()
    @Namespace private var trapScope

    func body(content: Content) -> some View { FocusTrapRepresentable(content: content.focusScope(trapScope), isActive: isActive, restoreStack: restoresFocus ? externalStack ?? localStack : nil) }
}

private struct FocusTrapRepresentable<Root: View>: NSViewRepresentable {
    struct HostedContent: View {
        let root: Root
        let environment: EnvironmentValues

        var body: some View { root.environment(\.self, environment) }
    }

    let content: Root
    let isActive: Bool
    let restoreStack: FocusRestoreStack?

    func makeNSView(context: Context) -> Host { Host(rootView: HostedContent(root: content, environment: context.environment)) }

    func updateNSView(_ view: Host, context: Context) {
        view.rootView = HostedContent(root: content, environment: context.environment)
        view.configure(isActive: isActive, restoreStack: restoreStack)
    }

    static func dismantleNSView(_ view: Host, coordinator _: Void) { view.deactivate() }

    @MainActor final class Host: NSHostingView<HostedContent> {
        private var requestedActive = false
        private weak var stack: FocusRestoreStack?
        private var capturedID: UUID?
        private weak var input: FocusModalityTracker?
        private var pendingInitialFocus = false
        private var observation: WindowObservation?

        isolated deinit { deactivate() }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            switch newWindow === (unsafe window) {
            case true: break
            case false: deactivate()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reconcile()
        }

        override func layout() {
            super.layout()
            focusWhenReady()
        }

        private func focusWhenReady() {
            switch (pendingInitialFocus, unsafe window) {
            case (true, let window?) where window.isKeyWindow && input?.activeTrap(in: window) === self:
                pendingInitialFocus = false
                let focused = FocusRestoreStack.unwrapResponder(window.firstResponder)
                pendingInitialFocus = !(focused.map { view in view !== self && view.isDescendant(of: self) } ?? false) && !FocusTrap.step(inside: self, in: window, backward: false)
            default: break
            }
        }

        func configure(isActive: Bool, restoreStack: FocusRestoreStack?) {
            switch stack === restoreStack {
            case true: break
            case false: deactivate()
            }
            stack = restoreStack
            requestedActive = isActive
            reconcile()
        }

        private func reconcile() {
            switch (requestedActive, unsafe window, input) {
            case (true, let window?, nil):
                capturedID = stack?.push(view: FocusRestoreStack.unwrapResponder(window.firstResponder), in: window, root: self)
                let tracker = FocusModalityTracker.for(window)
                tracker.addTrap(self)
                input = tracker
                observation = WindowObservation(for: window) { [weak self, weak window] event, _ in
                    switch event {
                    case .becameKey: self?.focusWhenReady()
                    case .willClose:
                        switch window {
                        case let closing?: self?.stack?.removeEntries(in: closing)
                        case nil: break
                        }
                        self?.deactivate()
                    default: break
                    }
                }
                pendingInitialFocus = true
                focusWhenReady()
            case (false, _, _), (true, nil, _): deactivate()
            case (true, _, .some): break
            }
        }

        func deactivate() {
            input.take()?.removeTrap(self)
            observation = nil
            pendingInitialFocus = false
            _ = capturedID.take().map { id in stack?.popAndRestore(id: id, requireKeyWindow: false) }
        }
    }
}
