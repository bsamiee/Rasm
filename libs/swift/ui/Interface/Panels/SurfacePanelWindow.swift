public import AppKit
internal import Foundation
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

open class SurfacePanelWindow: NSPanel {
    enum EscapeOwner: Comparable { case recording, contact, pointerLock }

    private struct EscapeHandler {
        weak var monitor: EventMonitor?
        let owner: EscapeOwner
        let accepts: @MainActor (NSEvent) -> Bool
    }

    private struct EscapeAction { weak var slot: EscapeSlot? }

    public var allowsKeyFocus = true
    public var allowsMainFocus = false
    public var constrainsToVisibleFrame = true
    public var onEscapeKey: (@MainActor () -> Bool)?
    public var onClickOutsideTextInput: (@MainActor () -> Void)?
    var inheritActivation: (@MainActor (NSRunningApplication) -> Void)?
    var onLayout: (@MainActor () -> Void)?
    var acceptsPress: (@MainActor (NSEvent) -> Bool)?
    var editingRegion: CGRect?
    var presentationID: UUID?
    private var shadowRefresh: Task<Void, Never>?
    private var escapeHandlers: [EscapeHandler] = []
    private var escapeActions: OrderedDictionary<ObjectIdentifier, EscapeAction> = [:]
    private var forwardingEscape = false

    public override var canBecomeKey: Bool { allowsKeyFocus }
    public override var canBecomeMain: Bool { allowsMainFocus }

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { constrainsToVisibleFrame ? super.constrainFrameRect(frameRect, to: screen) : frameRect }

    public override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        let previous = frame.size
        super.setFrame(frameRect, display: flag)
        refreshShadow(resizedFrom: previous)
    }

    open func glassChanged(to _: NSGlassEffectView?) {}

    func refreshShadow(resizedFrom previous: CGSize? = nil) {
        shadowRefresh =
            shadowRefresh
            ?? (previous == frame.size
                ? nil
                : Task { [weak self] in
                    self?.shadowRefresh = nil
                    self?.invalidateShadow()
                })
    }

    public override func layoutIfNeeded() {
        super.layoutIfNeeded()
        onLayout?()
    }

    // --- [ESCAPE]

    private var defersEscape: Bool {
        isBlockedByModalInput || hasMarkedText || NSTextInputContext.isComposing || (firstResponder as? NSTextView)?.isEditable == true || (firstResponder as? NSControl)?.currentEditor() != nil
    }

    func registerEscapeMonitor(_ monitor: EventMonitor?, for owner: EscapeOwner?, accepting accepts: @escaping @MainActor (NSEvent) -> Bool) {
        let others = escapeHandlers.filter { $0.monitor?.isActive == true && $0.monitor !== monitor }
        escapeHandlers = others + (owner.map { [EscapeHandler(monitor: monitor, owner: $0, accepts: accepts)] } ?? [])
    }

    func acceptsEscape(_ event: NSEvent, for monitor: EventMonitor) -> Bool { !defersEscape && responder(of: event) === monitor }

    fileprivate func register(_ slot: EscapeSlot) {
        escapeActions.removeAll { $0.value.slot == nil }
        escapeActions[ObjectIdentifier(slot)] = EscapeAction(slot: slot)
    }

    func retireEscapeActions() { (escapeActions, escapeHandlers, presentationID) = ([:], [], nil) }

    func handleMonitoredEscape(_ event: NSEvent, while isCurrent: () -> Bool = { true }) -> Bool {
        event.isUnmodifiedEscape && isCurrent() && responder(of: event) == nil && handleEscape(while: isCurrent)
    }

    public override func keyDown(with event: NSEvent) {
        switch event.type {
        case .keyDown where handleMonitoredEscape(event): ()
        case .keyDown where event.isUnmodifiedEscape:
            forwardingEscape = true
            defer { forwardingEscape = false }
            super.keyDown(with: event)
        default: super.keyDown(with: event)
        }
    }

    public override func cancelOperation(_ sender: Any?) {
        switch NSApp?.currentEvent {
        case _ where forwardingEscape: super.cancelOperation(sender)
        case let event? where handleMonitoredEscape(event): ()
        case let event? where event.isUnmodifiedEscape: super.cancelOperation(sender)
        case _ where handleEscape(while: { true }): ()
        default: super.cancelOperation(sender)
        }
    }

    private var activeTrap: NSView? { FocusModalityTracker.attached(to: self)?.activeTrap(in: self) }

    private func handleEscape(while isCurrent: () -> Bool) -> Bool {
        let responder = firstResponder
        let trap = activeTrap
        let presentation = presentationID
        func focused() -> EscapeSlot? {
            let inside = trap.map { FocusTrap.containsResponder(responder, inside: $0) } != false
            return inside ? escapeActions.values.reversed().lazy.compactMap(\.slot).first { $0.belongs(to: self, inside: trap) } : nil
        }
        func offer() -> Bool {
            let owner = focused()
            return owner?.action?() == true || !isCurrent() || presentation != presentationID || firstResponder !== responder || activeTrap !== trap || owner !== focused() || defersEscape
                || onEscapeKey?() == true
        }
        return !defersEscape && offer()
    }

    private func responder(of event: NSEvent) -> EventMonitor? {
        escapeHandlers.reversed().lazy.filter { handler in handler.monitor?.isActive == true && handler.accepts(event) }.min { first, second in first.owner < second.owner }?.monitor
    }

    // --- [PRESS]

    public override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown where acceptsPress?(event) == false: return
        case .leftMouseDown where leavesTextInput(at: event.locationInWindow) && makeFirstResponder(nil): onClickOutsideTextInput?()
        default: ()
        }
        super.sendEvent(event)
    }

    func owns(_ candidate: NSWindow) -> Bool { sequence(first: candidate) { $0.sheetParent ?? $0.parent }.contains { $0 === self } }

    private func leavesTextInput(at point: NSPoint) -> Bool {
        switch (firstResponder, contentView) {
        case (let editor as NSTextView, let content?) where editor.isEditable && (unsafe editor.window) === self:
            return editingRegion?.contains(content.topLeftPoint(content.convert(point, from: nil))) != true
                && content.hitTest(windowPoint: point)?.ancestry.contains { view in view is any NSTextInputClient || (view as? NSTextField)?.isEditable == true } != true
        default: return false
        }
    }
}

@MainActor private final class EscapeSlot {
    private struct Mount {
        weak var anchor: NSView?
        weak var panel: SurfacePanelWindow?
        let presentation: UUID?
        let action: @MainActor () -> Bool
    }

    private var mount: Mount?

    var action: (@MainActor () -> Bool)? { mount?.action }

    func belongs(to panel: SurfacePanelWindow, inside trap: NSView?) -> Bool {
        mount.map { mount in
            mount.panel === panel && mount.presentation == panel.presentationID
                && mount.anchor.map { anchor in (unsafe anchor.window) === panel && !anchor.isHiddenOrHasHiddenAncestor && trap.map { anchor.isDescendant(of: $0) } != false } == true
        } == true
    }

    func update(_ action: @escaping @MainActor () -> Bool, from anchor: NSView, in window: NSWindow?, presentation: UUID?) {
        let isStale = window == nil && mount?.anchor !== anchor
        mount = isStale ? mount : (window as? SurfacePanelWindow).map { Mount(anchor: anchor, panel: $0, presentation: presentation, action: action) }
        mount?.panel?.register(self)
    }
}

private struct EscapeRegistration: View {
    let action: @MainActor () -> Bool

    @Environment(\.dismissPanel) private var dismissal
    @State private var slot = EscapeSlot()

    var body: some View {
        Color.clear.windowAnchor(followsLayout: false) { [slot, action, dismissal] anchor, window in slot.update(action, from: anchor, in: window, presentation: dismissal?.presentationID) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSEvent { var isUnmodified: Bool { modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) } }

extension View {
    public func escapeAction(_ action: (@MainActor () -> Bool)?) -> some View { background { action.map { EscapeRegistration(action: $0).allowsHitTesting(false).accessibilityHidden(true) } } }
}
