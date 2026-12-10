public import AppKit
public import Foundation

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
        guard let id else {
            guard let top = entries.popLast() else { return (false, nil) }
            return (true, top.target)
        }
        guard let index = entries.lastIndex(where: { entry in entry.id == id }) else {
            return (false, nil)
        }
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
        if let editor = view as? NSTextView, editor.isFieldEditor {
            return editor.delegate as? NSView
        }
        return view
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
        let popped: (isTop: Bool, entry: WeakEntry)? =
            if let id {
                entries.lastIndex { candidate in candidate.id == id }.map { index in
                    (index == entries.index(before: entries.endIndex), entries.remove(at: index))
                }
            } else {
                entries.popLast().map { top in (true, top) }
            }
        guard let (isTop, entry) = popped,
            isTop,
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
