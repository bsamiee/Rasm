public import AppKit
internal import KeyLayout
public import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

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
            sequence(state: (pending: [root], seen: Set<ObjectIdentifier>())) { state -> NSView? in
                while let view = state.pending.popLast() {
                    guard state.seen.insert(ObjectIdentifier(view)).inserted else { continue }
                    state.pending.append(contentsOf: view.subviews.reversed())
                    if view !== root, isEligibleKeyView(view) {
                        return view
                    }
                }
                return nil
            }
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
        guard !candidates.isEmpty else { return false }
        let ordered = candidates.map(ObjectIdentifier.init)
        let currentID = FocusRestoreStack.unwrapResponder(window.firstResponder).map(ObjectIdentifier.init)
        guard let nextID = nextTarget(in: ordered, current: currentID, backward: backward),
            let nextView = candidates.first(where: { view in ObjectIdentifier(view) == nextID })
        else { return false }
        return window.makeFirstResponder(nextView)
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
            if isActive {
                activate()
            } else {
                deactivate()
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
