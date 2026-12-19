internal import Algorithms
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

    @discardableResult public func popAndRestore(id: UUID? = nil, requireKeyWindow: Bool = true) -> Bool { pop(id: id, restoresFocus: true, requireKeyWindow: requireKeyWindow) }

    fileprivate func pop(id: UUID?, restoresFocus: Bool, requireKeyWindow: Bool) -> Bool {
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
                let target = restoresFocus ? removed.view : nil
                entries[index] = WeakEntry(id: successor.id, view: target, window: successor.window, root: successor.root)
                return false
            case (true, _): return false
            case (false, _):
                let target = restoresFocus ? removed.view : nil
                return switch (removed.window, target) {
                case (let window?, let view?) where Self.canRestore(view, in: window, requireKeyWindow: requireKeyWindow): FocusTrap.focus(view, in: window)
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
        sequence(state: Array(root.subviews.reversed())) { views -> NSView? in
            switch views.popLast() {
            case let view?:
                views.append(contentsOf: view.subviews.reversed())
                return view
            case nil: return nil
            }
        }.filter(isEligibleKeyView)
    }

    public static func isEligibleKeyView(_ view: NSView) -> Bool { view.canBecomeKeyView && view.acceptsFirstResponder && !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty }

    @discardableResult static func focus(_ view: NSView, in window: NSWindow) -> Bool { window.makeFirstResponder(view) && containsResponder(window.firstResponder, inside: view) }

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

    fileprivate static func hasFocusedTarget(inside root: NSView, in window: NSWindow) -> Bool {
        FocusRestoreStack.unwrapResponder(window.firstResponder).map { view in view !== root && view.isDescendant(of: root) } ?? false
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func focusTrap(isActive: Bool = true, restoresFocus: Bool = true, restoreStack: FocusRestoreStack? = nil) -> some View {
        modifier(FocusTrapModifier(isActive: isActive, restoresFocus: restoresFocus, externalStack: restoreStack, allowsRestoration: { true }))
    }

    func focusTrap(isActive: Bool, restoreStack: FocusRestoreStack, allowsRestoration: @escaping @MainActor () -> Bool) -> some View {
        modifier(FocusTrapModifier(isActive: isActive, restoresFocus: true, externalStack: restoreStack, allowsRestoration: allowsRestoration))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct FocusTrapModifier: ViewModifier {
    let isActive: Bool
    let restoresFocus: Bool
    let externalStack: FocusRestoreStack?
    let allowsRestoration: @MainActor () -> Bool

    @State private var localStack = FocusRestoreStack()
    @Namespace private var trapScope

    func body(content: Content) -> some View {
        FocusTrapRepresentable(content: content.focusScope(trapScope), isActive: isActive, restoreStack: restoresFocus ? externalStack ?? localStack : nil, allowsRestoration: allowsRestoration)
    }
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
    let allowsRestoration: @MainActor () -> Bool

    func makeNSView(context: Context) -> Host { Host(rootView: HostedContent(root: content, environment: context.environment)) }

    func updateNSView(_ view: Host, context: Context) {
        view.rootView = HostedContent(root: content, environment: context.environment)
        view.configure(isActive: isActive, restoreStack: restoreStack, allowsRestoration: allowsRestoration)
    }

    static func dismantleNSView(_ view: Host, coordinator _: Void) { view.deactivate() }

    @MainActor final class Host: NSHostingView<HostedContent> {
        // --- [STATE]

        private struct Activation {
            enum InitialFocus { case pending, attempting, settled }

            let input: FocusModalityTracker
            let observation: WindowObservation
            let restoreID: UUID?
            var initialFocus: InitialFocus = .pending
        }

        private var requestedActive = false
        private weak var stack: FocusRestoreStack?
        private var allowsRestoration: @MainActor () -> Bool = { true }
        private var activation: Activation?

        isolated deinit { deactivate() }

        // --- [LIFECYCLE]

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            switch activation {
            case .some where newWindow !== (unsafe window): deactivate()
            default: break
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
            switch (activation, unsafe window) {
            case (let current?, let window?) where current.initialFocus == .pending && window.isKeyWindow && current.input.activeTrap(in: window) === self:
                activation?.initialFocus = .attempting
                let focused = FocusTrap.hasFocusedTarget(inside: self, in: window) || FocusTrap.step(inside: self, in: window, backward: false)
                switch activation?.observation {
                case let observation? where observation === current.observation: activation?.initialFocus = focused ? .settled : .pending
                default: break
                }
            default: break
            }
        }

        func configure(isActive: Bool, restoreStack: FocusRestoreStack?, allowsRestoration: @escaping @MainActor () -> Bool) {
            self.allowsRestoration = allowsRestoration
            switch activation {
            case .some where stack !== restoreStack: deactivate()
            default: break
            }
            stack = restoreStack
            requestedActive = isActive
            reconcile()
        }

        private func reconcile() {
            let target = requestedActive ? (unsafe window) : nil
            switch (target, activation) {
            case (let window?, nil):
                let restoreID = stack?.push(view: FocusRestoreStack.unwrapResponder(window.firstResponder), in: window, root: self)
                let tracker = FocusModalityTracker.for(window)
                tracker.addTrap(self)
                let observation = WindowObservation(for: window) { [weak self, weak window] event, _ in
                    switch (event, window) {
                    case (.becameKey, _): self?.focusWhenReady()
                    case (.willClose, let closing?):
                        self?.stack?.removeEntries(in: closing)
                        self?.deactivate()
                    default: break
                    }
                }
                activation = Activation(input: tracker, observation: observation, restoreID: restoreID)
                focusWhenReady()
            case (nil, _): deactivate()
            case (.some, .some): break
            }
        }

        func deactivate() {
            let ending = activation.take()
            ending?.input.removeTrap(self)
            switch ending?.restoreID {
            case let id?: _ = stack?.pop(id: id, restoresFocus: allowsRestoration(), requireKeyWindow: false)
            case nil: break
            }
        }
    }
}
