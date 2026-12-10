public import AppKit
public import Foundation
internal import KeyLayout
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

    public init(entries: [Entry] = []) {
        self.entries = entries
    }

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }
    public var topTarget: Target? { entries.last?.target }

    // --- [TRANSITIONS]

    @discardableResult
    public mutating func push(_ target: Target?, id: UUID = UUID()) -> UUID {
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
        guard let index else { return (false, nil) }
        let isTop = index == entries.index(before: entries.endIndex)
        let entry = entries.remove(at: index)
        return (isTop, isTop ? entry.target : nil)
    }

    public mutating func removeAll(where shouldRemove: (Entry) -> Bool) {
        entries.removeAll(where: shouldRemove)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class FocusRestoreStack {
    // --- [TYPES]

    private struct WeakEntry {
        let id: UUID
        weak var view: NSView?
        weak var window: NSWindow?
    }

    // --- [STATE]

    private var entries: [WeakEntry] = []

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    // --- [RESPONDER_RESOLUTION]

    public static func unwrapResponder(_ responder: NSResponder?) -> NSView? {
        guard let view = responder as? NSView else { return nil }
        return switch view {
            case let editor as NSTextView where editor.isFieldEditor: editor.delegate as? NSView
            default: view
        }
    }

    public static func canRestore(_ view: NSView, in window: NSWindow, requireKeyWindow: Bool = true) -> Bool {
        (unsafe view.window === window)
            && window.isVisible
            && (!requireKeyWindow || window.isKeyWindow)
            && view.acceptsFirstResponder
            && !view.isHiddenOrHasHiddenAncestor
    }

    // --- [STACK]

    @discardableResult
    public func push(from window: NSWindow?, id: UUID = UUID()) -> UUID {
        let target = Self.unwrapResponder(window?.firstResponder)
        return push(view: target, in: window, id: id)
    }

    @discardableResult
    public func push(view: NSView?, in window: NSWindow?, id: UUID = UUID()) -> UUID {
        pruneInvalid()
        entries.removeAll { entry in entry.id == id }
        entries.append(WeakEntry(id: id, view: view, window: window))
        return id
    }

    @discardableResult
    public func popAndRestore(id: UUID? = nil, requireKeyWindow: Bool = true) -> Bool {
        pruneInvalid()
        let index =
            switch id {
                case let id?: entries.lastIndex { entry in entry.id == id }
                case nil: entries.indices.last
            }
        guard let index else { return false }
        let isTop = index == entries.indices.last
        let entry = entries.remove(at: index)
        guard isTop,
            let window = entry.window,
            let target = entry.view,
            Self.canRestore(target, in: window, requireKeyWindow: requireKeyWindow)
        else { return false }
        return window.makeFirstResponder(target)
    }

    public func pruneInvalid() {
        entries.removeAll { entry in
            entry.window == nil || entry.view == nil
        }
    }

    public func clear() {
        entries.removeAll()
    }
}

@MainActor
public enum FocusTrap {
    // --- [TRAVERSAL]

    public nonisolated static func nextTarget<ID: Equatable>(
        in candidates: [ID],
        current: ID?,
        backward: Bool,
    ) -> ID? {
        guard !candidates.isEmpty else { return nil }
        guard let current, let index = candidates.firstIndex(of: current) else {
            return backward ? candidates.last : candidates.first
        }
        let step = backward ? -1 : 1
        let wrapped = (index + step + candidates.count) % candidates.count
        return candidates[wrapped]
    }

    public static func containsResponder(_ responder: NSResponder?, inside root: NSView) -> Bool {
        guard let target = FocusRestoreStack.unwrapResponder(responder) else { return false }
        return target === root || target.isDescendant(of: root)
    }

    public static func keyViews(inside root: NSView) -> [NSView] {
        Array(
            sequence(state: Array(root.subviews.reversed())) { pending -> NSView? in
                guard let view = pending.popLast() else { return nil }
                pending.append(contentsOf: view.subviews.reversed())
                return view
            }
            .lazy.filter { view in isEligibleKeyView(view) }
        )
    }

    public static func isEligibleKeyView(_ view: NSView) -> Bool {
        view.canBecomeKeyView
            && view.acceptsFirstResponder
            && !view.isHiddenOrHasHiddenAncestor
            && !view.visibleRect.isEmpty
    }

    public static func focusInitialTarget(inside root: NSView, in window: NSWindow) -> Bool {
        guard !containsResponder(window.firstResponder, inside: root),
            let initial = keyViews(inside: root).first
        else { return false }
        return window.makeFirstResponder(initial)
    }

    @discardableResult
    public static func step(inside root: NSView, in window: NSWindow, backward: Bool) -> Bool {
        let candidates = keyViews(inside: root)
        let ordered = candidates.map(ObjectIdentifier.init)
        let currentID = FocusRestoreStack.unwrapResponder(window.firstResponder).map(ObjectIdentifier.init)
        guard let nextID = nextTarget(in: ordered, current: currentID, backward: backward),
            let index = ordered.firstIndex(of: nextID)
        else { return false }
        return window.makeFirstResponder(candidates[index])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func focusTrap(
        isActive: Bool = true,
        restoresFocus: Bool = true,
        restoreStack: FocusRestoreStack? = nil,
    ) -> some View {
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

    private var stack: FocusRestoreStack {
        externalStack ?? localStack
    }

    func body(content: Content) -> some View {
        content
            .focusScope(trapScope)
            .background {
                FocusTrapRepresentable(isActive: isActive, restoresFocus: restoresFocus, stack: stack)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

private struct FocusTrapRepresentable: NSViewRepresentable {
    let isActive: Bool
    let restoresFocus: Bool
    let stack: FocusRestoreStack

    func makeNSView(context _: Context) -> TrapHostView {
        TrapHostView()
    }

    func updateNSView(_ view: TrapHostView, context _: Context) {
        view.configure(isActive: isActive, restoresFocus: restoresFocus, stack: stack)
    }

    static func dismantleNSView(_ view: TrapHostView, coordinator _: Void) {
        view.deactivate()
    }

    @MainActor
    final class TrapHostView: NSView {
        private static let tabKeyCode = Key.Special.tab.codes.key

        private var isActive = false
        private var restoresFocus = true
        private weak var stack: FocusRestoreStack?
        private var capturedID: UUID?
        private var monitor: Any?

        isolated deinit {
            tearDownMonitor()
        }

        override func hitTest(_: NSPoint) -> NSView? {
            nil
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== (unsafe window) {
                deactivate()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if isActive, unsafe window != nil {
                activate()
            }
        }

        func configure(isActive: Bool, restoresFocus: Bool, stack: FocusRestoreStack) {
            if self.stack !== stack || !restoresFocus, let id = capturedID.take() {
                _ = self.stack?.popAndRestore(id: id)
            }
            self.restoresFocus = restoresFocus
            self.stack = stack
            let changed = self.isActive != isActive
            self.isActive = isActive
            guard changed || (isActive && monitor == nil) else { return }
            switch isActive {
                case true: activate()
                case false: deactivate()
            }
        }

        private func activate() {
            guard let window = unsafe self.window else { return }
            if restoresFocus, capturedID == nil {
                capturedID = stack?.push(from: window)
            }
            installMonitor()
            if let root = unsafe superview {
                _ = FocusTrap.focusInitialTarget(inside: root, in: window)
            }
        }

        func deactivate() {
            tearDownMonitor()
            if let id = capturedID.take(), restoresFocus {
                _ = stack?.popAndRestore(id: id)
            }
        }

        private func installMonitor() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self,
                    isActive,
                    let window = unsafe window,
                    window.isKeyWindow,
                    event.window === window,
                    event.keyCode == Self.tabKeyCode,
                    event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
                    let root = unsafe superview
                else { return event }
                let backward = event.modifierFlags.contains(.shift)
                return FocusTrap.step(inside: root, in: window, backward: backward) ? nil : event
            }
        }

        private func tearDownMonitor() {
            if let monitor = monitor.take() {
                NSEvent.removeMonitor(monitor)
            }
        }
    }
}
